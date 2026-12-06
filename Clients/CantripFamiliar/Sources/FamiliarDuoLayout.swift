import ObjectiveC
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Native iPhone Duo layout, hinge/fold observation, horizontal top navigation/action bar,
// full-width side-column hiding, and Space viewport model for Familiar:
// - All Duo poses (folded, unfolded landscape, unfolded upright): right vertical bar / right app
//   rail is disabled so the main screen expands to 100% full width, and navigation + actions live
//   in one horizontal top row (`FamiliarTopBar`) above content (or `< Back` + Space actions inside
//   an open Space).
// - Side-column Duo poses (folded & unfolded landscape) hide the system 84 pt status column via
//   `.toolbarVerticalBehavior(.disabled)` + root `prefersStatusBarHidden` and show a compact
//   `FamiliarStatusStrip` (time + battery) at the top, avoiding camera cutouts.
// - Unfolded upright keeps the native top iOS status bar and simply drops the 64 pt right rail.
// - Regular iPhone keeps its native bottom 3-tab bar and per-screen headers; iPad keeps its sidebar.
// - Book / Tabletop bent hinge exposes exact division crease rect to Space WebViews.

// MARK: - Layout Metrics

enum FamiliarDuoLayoutMetrics {
    static let sidebarWidth: CGFloat = 248
    static let accessibilitySidebarWidth: CGFloat = 300
    static let minimumContentWidthBesideSidebar: CGFloat = 400
    static let appRailWidth: CGFloat = 64
    static let statusStripHeight: CGFloat = 24
    static let statusOcclusionGap: CGFloat = 8

    /// Merges observed `ChatDisplayTraits` with `FamiliarHingeStatus` and remembered Duo window size
    /// so Duo posture resolves cleanly even when `.toolbarVerticalBehavior(.disabled)` causes
    /// `verticalBarEdge` to read `.unspecified`.
    static func effectiveTraits(
        displayTraits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        windowSize: CGSize,
        isPad: Bool
    ) -> ChatDisplayTraits {
        var resolved = displayTraits
        if windowSize.width > 0 && windowSize.height > 0 {
            resolved.isLandscape = windowSize.width > windowSize.height
        }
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
            } else if shortSide > 0 {
                resolved.isFolded = true
                resolved.isHingeOpen = false
            }
        case .none:
            break
        }
        return resolved
    }

    /// True whenever Familiar is running on an iPhone Duo (keyed off hinge/fold state so disabling
    /// the vertical bar never causes a feedback loop when `verticalBarEdge` turns `.unspecified`).
    static func isDuoDevice(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        isPad: Bool
    ) -> Bool {
        guard !isPad else { return false }
        return hingeStatus != .none || traits.hasVerticalBar || traits.isFolded || traits.isHingeOpen
    }

    /// True on every iPhone Duo pose: Familiar moves the right vertical bar / rail into a horizontal
    /// top row so the main screen gets the full width.
    static func usesTopHorizontalBar(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        isPad: Bool
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
    }

    /// True on Duo poses where iOS puts the status bar in an 84 pt side column (folded in any
    /// orientation, and unfolded landscape). False on unfolded upright (status bar is already on top)
    /// and on non-Duo devices.
    static func hidesSystemSideColumn(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        isPad: Bool
    ) -> Bool {
        guard isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad) else { return false }
        return traits.isFolded || traits.isLandscape
    }

    /// When a window can't keep at least 400 pt of content beside the sidebar (unfolded Duo upright
    /// or narrow split-screen), slide the sidebar over the dimmed content instead of squishing it.
    static func overlaysSidebar(containerWidth: CGFloat, sidebarWidth: CGFloat = sidebarWidth) -> Bool {
        containerWidth > 0 && containerWidth - sidebarWidth < minimumContentWidthBesideSidebar
    }

    /// True when Familiar uses the toggleable side-by-side or overlay left sidebar (unfolded Duo or regular iPad).
    static func usesSidebarNavigation(
        traits: ChatDisplayTraits,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isPad: Bool
    ) -> Bool {
        traits.isUnfoldedDuo || (isPad && horizontalSizeClass == .regular)
    }

    /// True on a folded iPhone Duo: navigation drawer slides in from the left edge.
    static func usesDrawerNavigation(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus = .none,
        isPad: Bool = false
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad) && !traits.isUnfoldedDuo
    }

    /// Bottom tab bar is shown only on regular compact iPhones (never on Duo or regular iPad).
    static func showsBottomTabBar(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus = .none,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isPad: Bool
    ) -> Bool {
        !isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
            && !usesSidebarNavigation(traits: traits, horizontalSizeClass: horizontalSizeClass, isPad: isPad)
    }

    /// Places the compact time + battery status strip inside the top safe-area band (folded Duo
    /// camera band, staying clear of hardware occlusions) or in a slim top row above the top bar
    /// when `safe.top` is smaller than the strip (unfolded/folded landscape).
    static func statusStripRect(
        screen: CGSize,
        safe: EdgeInsets,
        occlusions: [CGRect] = []
    ) -> (rect: CGRect, addsTopHeight: CGFloat) {
        let width = max(0, screen.width - safe.leading - safe.trailing)
        let fitsInSafeTop = safe.top >= statusStripHeight + 4
        let y = fitsInSafeTop ? ((safe.top - statusStripHeight) / 2).rounded() : safe.top
        var rect = CGRect(x: safe.leading, y: y, width: width, height: statusStripHeight)
        for cutout in occlusions where cutout.minY < rect.maxY && cutout.maxY > rect.minY {
            if cutout.midX >= rect.midX {
                rect.size.width = max(0, min(rect.maxX, cutout.minX - statusOcclusionGap) - rect.minX)
            } else {
                let minX = max(rect.minX, cutout.maxX + statusOcclusionGap)
                rect.size.width = max(0, rect.maxX - minX)
                rect.origin.x = minX
            }
        }
        return (rect, fitsInSafeTop ? 0 : statusStripHeight)
    }
}

// MARK: - Environment Keys

private struct FamiliarHingeStatusKey: EnvironmentKey {
    static let defaultValue: FamiliarHingeStatus = .none
}

private struct SimulatedFamiliarFoldKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

private struct FamiliarUsesTopBarKey: EnvironmentKey {
    static let defaultValue: Bool = false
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

    /// True when Familiar renders its unified horizontal top nav/action bar on iPhone Duo.
    var familiarUsesTopBar: Bool {
        get { self[FamiliarUsesTopBarKey.self] }
        set { self[FamiliarUsesTopBarKey.self] = newValue }
    }
}

// MARK: - Duo System Status Column Control

/// Hides the iPhone Duo's 84 pt vertical status column on folded & landscape poses so Familiar's
/// main screen expands to 100% full width. On iOS 27.1+, SwiftUI's `.statusBarHidden` alone does
/// not reach the vertical column; patching the root hosting controller's `prefersStatusBarHidden`
/// paired with `.toolbarVerticalBehavior(.disabled)` releases the entire 84 pt column cleanly.
@MainActor
enum FamiliarSystemBars {
    private static var statusBarHidden = false

    static func setStatusBarHidden(_ hidden: Bool) {
        statusBarHidden = hidden
        #if canImport(UIKit)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                guard let root = window.rootViewController else { continue }
                FamiliarRootControllerPatch.orBool(
                    #selector(getter: UIViewController.prefersStatusBarHidden),
                    on: type(of: root)
                ) {
                    MainActor.assumeIsolated { FamiliarSystemBars.statusBarHidden }
                }
                root.setNeedsStatusBarAppearanceUpdate()
            }
        }
        #endif
    }
}

#if canImport(UIKit)
@MainActor
private enum FamiliarRootControllerPatch {
    private static var patched = Set<String>()

    static func orBool(_ selector: Selector, on cls: AnyClass, flag: @escaping () -> Bool) {
        guard patched.insert("\(ObjectIdentifier(cls).hashValue):\(selector)").inserted,
              let method = class_getInstanceMethod(cls, selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let inherited = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let override: @convention(block) (AnyObject) -> Bool = { flag() || inherited($0, selector) }
        let imp = imp_implementationWithBlock(override)
        if !class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) {
            method_setImplementation(method, imp)
        }
    }
}
#endif

/// Compact time + battery strip shown at the top when Familiar hides the Duo's side status column.
struct FamiliarStatusStrip: View {
    @StateObject private var battery = FamiliarBatteryMonitor()

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: 8) {
                Text(context.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                Spacer(minLength: 4)
                if let level = battery.level {
                    HStack(spacing: 4) {
                        Image(systemName: battery.symbol)
                            .foregroundStyle(level < 0.2 && !battery.charging ? Color.red : Color.white.opacity(0.85))
                        Text(level, format: .percent.precision(.fractionLength(0)))
                    }
                }
            }
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("familiar.status.strip")
        }
    }
}

@MainActor
private final class FamiliarBatteryMonitor: ObservableObject {
    @Published private(set) var level: Double?
    @Published private(set) var charging = false
    private var observers: [NSObjectProtocol] = []

    init() {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        refresh()
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        #endif
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    var symbol: String {
        if charging { return "battery.100percent.bolt" }
        switch level ?? 0 {
        case ..<0.13: return "battery.0percent"
        case ..<0.38: return "battery.25percent"
        case ..<0.63: return "battery.50percent"
        case ..<0.88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private func refresh() {
        #if os(iOS)
        let device = UIDevice.current
        level = device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil
        charging = device.batteryState == .charging || device.batteryState == .full
        #endif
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

    /// Returns hardware camera / sensor occlusion rects in `geometry`'s local coordinate space.
    static func occlusions(in geometry: GeometryProxy) -> [CGRect] {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            return geometry.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed).map(\.frame)
        }
        #endif
        return []
    }
}

// MARK: - Duo Vertical Bar Disabler & Horizontal Top Bar

/// Disables the iPhone Duo's system vertical bar and hides navigation/bottom bars so Familiar
/// reclaims the full screen width and renders its own horizontal top bar cleanly.
struct FamiliarDuoDisableVerticalBar: ViewModifier {
    let disabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *), disabled {
            content
                .toolbar(.hidden, for: .navigationBar)
                .toolbar(.hidden, for: .bottomBar)
                .toolbarVerticalBehavior(.disabled)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Unified horizontal top navigation & action bar for iPhone Duo (replaces the right vertical bar
/// and upright app rail across folded, unfolded landscape, and unfolded upright poses).
struct FamiliarTopBar: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isUnfolded: Bool
    let isSidebarOpen: Bool
    let containerWidth: CGFloat
    let onToggleNavigation: () -> Void

    private var showsTabIcons: Bool { containerWidth >= 560 }
    private var showsInlineStatus: Bool { containerWidth >= 740 }

    private var statusColor: Color {
        if remote.selectedSession?.isStreaming == true {
            return Color(red: 0.96, green: 0.76, blue: 0.42)
        }
        switch remote.connectionState {
        case .connected: return .green
        case .reconnecting: return .orange
        case .disconnected: return .gray
        }
    }

    private var statusSubtitle: String {
        FamiliarChatPresentation.headerStatusSubtitle(
            session: remote.selectedSession,
            isConnected: remote.isConnected,
            serverName: remote.servers.selected?.name
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                onToggleNavigation()
            } label: {
                Image(systemName: isUnfolded ? "sidebar.left" : "line.3.horizontal")
                    .symbolVariant(isUnfolded && isSidebarOpen ? .fill : .none)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isUnfolded
                    ? (isSidebarOpen ? "Hide Navigation" : "Show Navigation")
                    : "Open Navigation"
            )
            .accessibilityIdentifier(isUnfolded ? "familiar.duo.sidebar" : "familiar.duo.menu")

            HStack(spacing: 2) {
                ForEach(FamiliarTab.allCases) { tab in
                    let selected = store.selectedTab == tab
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        store.selectedTab = tab
                    } label: {
                        HStack(spacing: 5) {
                            if tab == .chat {
                                Circle()
                                    .fill(statusColor)
                                    .frame(width: 6, height: 6)
                            } else if showsTabIcons {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(tab.title)
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                .lineLimit(1)
                            if tab == .today && !store.suggestions.isEmpty {
                                Text(store.suggestions.count > 9 ? "9+" : "\(store.suggestions.count)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                            }
                        }
                        .foregroundStyle(selected ? .white : .white.opacity(0.68))
                        .padding(.horizontal, showsTabIcons ? 11 : 9)
                        .frame(minHeight: 32)
                        .background(
                            Capsule().fill(selected ? Color.white.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("familiar.top.tab.\(tab.rawValue)")
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))

            if showsInlineStatus {
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(remote.isConfigured ? .white : .white.opacity(0.35))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Start live voice mode")
                .accessibilityIdentifier("familiar.duo.voice")

                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingNewSpaceSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Create a Space")
                .accessibilityIdentifier("familiar.duo.newSpace")

                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("familiar.duo.settings")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.07, green: 0.078, blue: 0.115).ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Divider().overlay(Color.white.opacity(0.08))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Familiar navigation bar")
        .accessibilityIdentifier("familiar.top.bar")
    }
}

/// Small numeric badge anchored on the upper-right rim of a button (suggestions count).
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
