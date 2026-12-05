import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Native iPhone Duo layout, hinge/fold observation, vertical bar / app rail, and Space viewport
// model for Familiar. Follows Cantrip's Duo HIG:
// - Rails hold ONLY actions (never navigation tabs/sections); sections live in the left menu.
// - Folded Duo: system vertical bar + slide-in left drawer (swipe right anywhere to open).
// - Unfolded Duo landscape: system vertical bar + persistent toggleable sidebar beside content.
// - Unfolded Duo upright / narrow split: app-drawn right rail + overlay sidebar (starts closed).
// - Book / Tabletop bent hinge: exposes exact division crease rect to Space WebViews.

// MARK: - Layout Metrics

enum FamiliarDuoLayoutMetrics {
    static let sidebarWidth: CGFloat = 248
    static let accessibilitySidebarWidth: CGFloat = 300
    static let minimumContentWidthBesideSidebar: CGFloat = 400
    static let appRailWidth: CGFloat = 64

    /// Merges observed `ChatDisplayTraits` with `FamiliarHingeStatus` and remembered Duo window size
    /// so an unfolded upright Duo (where `hasVerticalBar == false`) activates the app rail immediately
    /// on cold launch before the first hinge event fires.
    static func effectiveTraits(
        displayTraits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        windowSize: CGSize,
        isPad: Bool
    ) -> ChatDisplayTraits {
        var resolved = displayTraits
        if isPad {
            resolved.allowsSidebarLayout = false
            return resolved
        }
        switch hingeStatus {
        case .closed:
            resolved.isFolded = true
            resolved.isHingeOpen = false
        case .open, .partial:
            resolved.isFolded = false
            resolved.isHingeOpen = true
        case .unknown:
            let shortSide = min(windowSize.width, windowSize.height)
            if shortSide >= 520 {
                resolved.isFolded = false
                resolved.isHingeOpen = true
            }
        case .none:
            break
        }
        return resolved
    }

    /// When a window can't keep at least 400 pt of content beside the sidebar (unfolded Duo upright
    /// or narrow split-screen), slide the sidebar over the dimmed content instead of squishing it.
    static func overlaysSidebar(containerWidth: CGFloat, sidebarWidth: CGFloat = sidebarWidth) -> Bool {
        containerWidth > 0 && containerWidth - sidebarWidth < minimumContentWidthBesideSidebar
    }

    /// True when Familiar uses the side-by-side or overlay left sidebar (unfolded Duo or regular iPad).
    static func usesSidebarNavigation(
        traits: ChatDisplayTraits,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isPad: Bool
    ) -> Bool {
        traits.isUnfoldedDuo || (isPad && horizontalSizeClass == .regular)
    }

    /// True on a folded iPhone Duo: system vertical bar holds actions and navigation lives in the left drawer.
    static func usesDrawerNavigation(traits: ChatDisplayTraits) -> Bool {
        traits.hasDuoBar && !traits.isUnfoldedDuo
    }

    /// Bottom tab bar is shown only on regular compact iPhones (never on Duo or regular iPad).
    static func showsBottomTabBar(
        traits: ChatDisplayTraits,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isPad: Bool
    ) -> Bool {
        !traits.hasDuoBar && !usesSidebarNavigation(traits: traits, horizontalSizeClass: horizontalSizeClass, isPad: isPad)
    }
}

// MARK: - Hinge & Fold Division Environment

private struct FamiliarHingeStatusKey: EnvironmentKey {
    static let defaultValue: FamiliarHingeStatus = .none
}

private struct SimulatedFamiliarFoldKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

extension EnvironmentValues {
    var familiarHingeStatus: FamiliarHingeStatus {
        get { self[FamiliarHingeStatusKey.self] }
        set { self[FamiliarHingeStatusKey.self] = newValue }
    }

    /// Lets unit tests and previews simulate an active Duo hinge division crease.
    var simulatedFamiliarFold: CGRect? {
        get { self[SimulatedFamiliarFoldKey.self] }
        set { self[SimulatedFamiliarFoldKey.self] = newValue }
    }
}

/// Observes the Duo hinge status via iOS 27.1+ `onHingeChange` and broadcasts it in the environment.
struct FamiliarHingeObserver: ViewModifier {
    @AppStorage("familiar.device.hasHinge") private var rememberedHinge = false
    @State private var status: FamiliarHingeStatus?
    var onChange: (FamiliarHingeStatus) -> Void = { _ in }

    private var resolved: FamiliarHingeStatus {
        status ?? (rememberedHinge ? .unknown : .none)
    }

    func body(content: Content) -> some View {
        observing(content)
            .environment(\.familiarHingeStatus, resolved)
            .onChange(of: resolved, initial: true) { _, value in onChange(value) }
    }

    @ViewBuilder private func observing(_ content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                guard let hinge = context.hinge else {
                    rememberedHinge = false
                    status = .none
                    return
                }
                rememberedHinge = true
                switch hinge.status {
                case .closed: status = .closed
                case .partiallyOpen: status = .partial
                case .fullyOpen: status = .open
                default: status = .unknown
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

enum FamiliarDivisionReader {
    /// Returns the active Duo hinge division crease in `geometry`'s local coordinate space.
    static func activeFold(in geometry: GeometryProxy, simulated: CGRect? = nil) -> CGRect? {
        if let simulated { return simulated }
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            return geometry.reservedRegions(kind: .division).first(where: \.isActive)?.frame
        }
        #endif
        return nil
    }
}

// MARK: - Duo Action Bar (Vertical System Bar + Upright App Rail)

/// Actions placed in the iPhone Duo's one edge rail (never navigation tabs/sections).
struct FamiliarDuoBarItems {
    /// Navigation drawer (folded), sidebar toggle (unfolded), or Edit Space (inside a Space).
    var leading: AnyView
    /// Secondary action: Speech mode on root tabs, Refresh Data inside a Space.
    var secondary: AnyView?
    /// Tertiary action: New Space on root tabs, Pin/Unpin inside a Space.
    var tertiary: AnyView?
    /// Trailing action: Settings on root tabs, Space options menu inside a Space.
    var trailing: AnyView
}

/// Re-ID key for the Duo vertical toolbar whenever its item set or posture changes,
/// preventing empty glass slots across fold/unfold/Space transitions on iOS 27.1+.
struct FamiliarDuoBarLayout: Hashable {
    let toolbar: ChatToolbarLayout
    let isSpaceOpen: Bool
    let hasSecondary: Bool
    let hasTertiary: Bool
}

/// Places Familiar's action items in the Duo's native vertical bar (folded and unfolded landscape)
/// and hides the horizontal navigation bar so no black bars appear top or bottom.
struct FamiliarDuoVerticalBar: ViewModifier {
    let items: FamiliarDuoBarItems

    func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            content
                .toolbar(.hidden, for: .navigationBar)
                .toolbar(.visible, for: .bottomBar)
                .toolbar { toolbarItems }
                .toolbarVerticalBehavior(.automatic)
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if AGENTGATEWAY_DUO_SDK
    @available(iOS 27.1, *)
    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            items.leading.environment(\.cantripSystemBarItem, true)
        }
        .axisBehavior(.verticalPreferred)

        if let secondary = items.secondary {
            ToolbarItem(placement: .bottomBar) {
                secondary.environment(\.cantripSystemBarItem, true)
            }
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.low)
        }

        if let tertiary = items.tertiary {
            ToolbarItem(placement: .bottomBar) {
                tertiary.environment(\.cantripSystemBarItem, true)
            }
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.low)
        }

        ToolbarItem(placement: .bottomBar) {
            items.trailing.environment(\.cantripSystemBarItem, true)
        }
        .axisBehavior(.verticalPreferred)
        .visibilityPriority(.low)
    }
    #endif
}

/// App-drawn right-edge rail for an unfolded iPhone Duo held upright (where the system bar
/// runs along the top). Mirrors `CantripDuoAppRail`: thumb-reachable capsule at the bottom.
struct FamiliarDuoAppRail: View {
    let items: FamiliarDuoBarItems

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            VStack(spacing: 6) {
                items.leading
                items.secondary
                items.tertiary
                items.trailing
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.vertical, 12)
        .frame(width: FamiliarDuoLayoutMetrics.appRailWidth)
        .frame(maxHeight: .infinity)
        .background(Color(red: 0.06, green: 0.068, blue: 0.10), ignoresSafeAreaEdges: .all)
        .overlay(alignment: .leading) {
            Divider().overlay(Color.white.opacity(0.09)).ignoresSafeArea()
        }
        .ignoresSafeArea(.keyboard)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Familiar actions")
        .accessibilityIdentifier("familiar.duo.rail")
    }
}

/// Small numeric badge anchored on the upper-right rim of a Duo rail button (suggestions count).
struct FamiliarRailBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 9 ? "9+" : "\(count)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1.5)
                .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                .offset(x: 6, y: -6)
        }
    }
}

// MARK: - Unified Left Navigation Menu (Duo Sidebar, Duo Drawer, iPad Sidebar)

enum FamiliarMenuPlacement {
    case beside
    case drawer
    case iPad
}

struct FamiliarSidebarView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let placement: FamiliarMenuPlacement
    let showsFooterSettings: Bool
    let onDismiss: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var sidebarWidth: CGFloat {
        dynamicTypeSize.isAccessibilitySize
            ? FamiliarDuoLayoutMetrics.accessibilitySidebarWidth
            : FamiliarDuoLayoutMetrics.sidebarWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                Text("Familiar")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Circle()
                    .fill(remote.isConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(remote.isConnected ? "Connected" : "Reconnecting")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)

            VStack(spacing: 4) {
                ForEach(FamiliarTab.allCases) { tab in
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        store.selectedTab = tab
                        if placement == .drawer { onDismiss() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 22)
                            Text(tab.title)
                                .font(.system(size: 15, weight: .medium))
                            Spacer()
                            if tab == .today && !store.suggestions.isEmpty {
                                Text("\(store.suggestions.count)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                                    .foregroundStyle(.black)
                            } else if tab == .spaces && !store.spaces.isEmpty {
                                Text("\(store.spaces.count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(store.selectedTab == tab ? .white : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(store.selectedTab == tab ? Color.white.opacity(0.11) : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("familiar.menu.\(tab.rawValue)")
                }
            }
            .padding(.horizontal, 8)

            if !store.pinnedSpaces.isEmpty {
                Divider().overlay(Color.white.opacity(0.08)).padding(.vertical, 8)
                Text("PINNED SPACES")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 2)

                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(store.pinnedSpaces) { space in
                            Button {
                                guard CantripSwipeTaps.allowsTap() else { return }
                                if placement == .drawer { onDismiss() }
                                store.openSpace(id: space.id)
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: space.symbol)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Color(hex: space.accent) ?? .accentColor)
                                        .frame(width: 20)
                                    Text(space.name)
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.9))
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("familiar.menu.space.\(space.id)")
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }

            Spacer(minLength: 8)

            if showsFooterSettings {
                Divider().overlay(Color.white.opacity(0.08))
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    if placement == .drawer { onDismiss() }
                    store.showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.menu.settings")
            }
        }
        .frame(width: placement == .drawer ? nil : sidebarWidth)
        .frame(maxWidth: placement == .drawer ? .infinity : nil, maxHeight: .infinity)
        .background(Color(red: 0.07, green: 0.078, blue: 0.115), ignoresSafeAreaEdges: .all)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
        .accessibilityIdentifier(placement == .drawer ? "familiar.drawer" : "familiar.sidebar")
    }
}
