import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Familiar's shell: Suggestions, Dashboard and Companion. iPhone (and the folded Duo) open each
/// from a home screen with Back at the top left; the unfolded Duo shows Suggestions and Dashboard
/// on the left of the fold and the Companion on the right.
struct FamiliarRootView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var displayTraits = ChatDisplayTraits()
    @State private var hingeStatus: FamiliarHingeStatus = .none
    @State private var containerSize: CGSize = .zero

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
            // UI tests on the Duo simulator: its hinge helper reports no hinge, so
            // "-FamiliarUITestUnknownHinge YES" uses the size rule the app applies when the state is unknown.
            hingeStatus: hingeStatus == .none && UserDefaults.standard.bool(forKey: "FamiliarUITestUnknownHinge") ? .unknown : hingeStatus,
            windowSize: containerSize,
            isPad: isPad
        )
    }

    private var isDuoDevice: Bool {
        FamiliarDuoLayoutMetrics.isDuoDevice(traits: effectiveTraits, hingeStatus: hingeStatus, isPad: isPad)
    }

    private var usesTopHorizontalBar: Bool {
        FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: effectiveTraits, hingeStatus: hingeStatus, isPad: isPad)
    }

    private var hidesSystemSideColumn: Bool {
        FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: effectiveTraits, hingeStatus: hingeStatus, isPad: isPad)
    }

    /// Two panes: the unfolded Duo (or a wide iPad window), never the folded Duo or an iPhone.
    private var isTwoPane: Bool {
        (effectiveTraits.isUnfoldedDuo || isPad) && containerSize.width >= FamiliarDuoLayoutMetrics.minimumSplitWidth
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
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("familiar.toast")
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: store.toastMessage)
        .modifier(FamiliarRootObservers(store: store, remote: remote, isTwoPane: isTwoPane))
        .familiarDismissKeyboardOnTap()
        .modifier(FamiliarSheets(env: env, remote: remote, store: store))
        .cantripPersonalMascot(remote.privateMascot)
        .cantripHostMascot(remote.hostMascot)
        .modifier(FamiliarMascotNameProvider(mascot: remote.hostMascot))
    }

    // MARK: - Paired shell

    @ViewBuilder
    private var pairedShell: some View {
        Group {
            if usesTopHorizontalBar {
                GeometryReader { geo in duoShell(geo: geo) }
            } else {
                VStack(spacing: 0) {
                    FamiliarHeader(store: store, remote: remote, isTwoPane: isTwoPane, showsInlineClockAndBattery: false)
                        .padding(.vertical, 4)
                    content
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
            }
        }
        .background(FamiliarDaylightSky())
    }

    private func duoShell(geo: GeometryProxy) -> some View {
        let safe = geo.safeAreaInsets
        let screen = CGSize(width: geo.size.width + safe.leading + safe.trailing,
                            height: geo.size.height + safe.top + safe.bottom)
        let topLayout = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: screen, safe: safe,
            occlusions: FamiliarDivisionReader.screenOcclusions(in: geo),
            isLandscape: screen.width > screen.height
        )
        let trailingEdgeInset: CGFloat = hidesSystemSideColumn ? 0 : safe.trailing
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Color.clear.frame(height: topLayout.headerBackgroundHeight)
                content
                    .padding(.leading, safe.leading)
                    .padding(.trailing, trailingEdgeInset)
            }
            FamiliarHeader(store: store, remote: remote, isTwoPane: isTwoPane, showsInlineClockAndBattery: hidesSystemSideColumn)
                .frame(width: topLayout.barRect.width, height: topLayout.barRect.height)
                .offset(x: topLayout.barRect.minX, y: topLayout.barRect.minY)
        }
        .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
        .onChange(of: geo.size, initial: true) { _, size in containerSize = size }
    }

    /// The pages, and voice mode over them: outside the fold's branch, so folding never ends a call,
    /// and the pages keep their place and drafts underneath.
    private var content: some View {
        ZStack {
            VStack(spacing: 0) {
                FamiliarTimerStrip(timers: .shared)
                if isTwoPane {
                    FamiliarTwoPane(store: store, remote: remote)
                } else {
                    FamiliarCompactPages(store: store, remote: remote)
                }
            }
            .opacity(store.showingVoiceMode ? 0 : 1)
            .allowsHitTesting(!store.showingVoiceMode)
            .accessibilityHidden(store.showingVoiceMode)
            if store.showingVoiceMode {
                FamiliarVoiceView(store: store, remote: remote, isTwoPane: isTwoPane) { store.showingVoiceMode = false }
                    .cantripSpaceSwipeBack { store.showingVoiceMode = false }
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
    }}

/// Sheets, off `FamiliarRootView.body`'s own frame.
private struct FamiliarSheets: ViewModifier {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $store.showingSettings) {
                FamiliarSettingsView(env: env, remote: remote, store: store)
                    .cantripPersonalMascot(remote.privateMascot)
                    .cantripHostMascot(remote.hostMascot)
            }
            .sheet(item: $store.editingSuggestion) { suggestion in
                FamiliarSuggestionEditSheet(store: store, suggestion: suggestion)
            }
            .sheet(item: $store.openedTile) { kind in
                FamiliarTileDetailView(store: store, kind: kind)
            }
            .sheet(item: $store.presentedCanvas) { canvas in
                NavigationStack {
                    ScrollView { FamiliarInlineCanvasBubble(canvas: canvas).padding(12) }
                        .navigationTitle(canvas.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { store.presentedCanvas = nil }
                            }
                        }
                }
            }
    }
}

extension FamiliarDashboardTile.Kind: Identifiable {
    var id: String { rawValue }
}

/// The root view's change observers, kept out of `FamiliarRootView.body` so its arm64 frame stays
/// under the Release stack audit's limit (chained modifiers each add a stack slot).
private struct FamiliarRootObservers: ViewModifier {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isTwoPane: Bool

    private var companionVisible: Bool {
        remote.isConfigured && (isTwoPane || store.section == .companion)
    }

    private func syncVisibleTab() {
        store.isCompanionVisible = companionVisible
        remote.setVisibleTab(companionVisible ? CantripFamiliarIdentity.sessionID : nil)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { syncVisibleTab() }
            .onChange(of: store.section) { _, _ in
                FamiliarKeyboard.dismiss()
                syncVisibleTab()
            }
            .onChange(of: isTwoPane) { _, _ in syncVisibleTab() }
            .onChange(of: remote.isConfigured) { _, _ in syncVisibleTab() }
            .onChange(of: store.showingVoiceMode) { _, open in if open { FamiliarKeyboard.dismiss() } }
    }
}
