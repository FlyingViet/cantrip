import ObjectiveC
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Native iPhone Duo layout, hinge/fold observation, single-row inline top bar, full-width
// side-column hiding, and Space viewport model for Familiar:
// - All Duo poses (folded, unfolded landscape, unfolded upright): right vertical bar / right app
//   rail is disabled so the main screen expands to 100% full width.
// - Navigation (Chat, Today, Spaces, Pinned Spaces) lives in the left drawer/sidebar (swipe right
//   from left anywhere or tap the top-left menu/sidebar button), removing tabs from the top bar.
// - Top chrome collapses into ONE single horizontal row inline with the time & battery indicator:
//   left = menu/sidebar button (with suggestions badge) + time & battery (moved left, away from
//   the top-right camera) + optional inline status; right = Voice / New Space / Settings capsule,
//   automatically clamped clear of hardware camera occlusions.
// - Regular iPhone keeps its native bottom 3-tab bar and per-screen headers; iPad keeps its sidebar.
// - Book / Tabletop bent hinge exposes exact division crease rect to Space WebViews.

// MARK: - Layout Metrics

/// Resolved screen-coordinate frames for Familiar's unified single-row Duo top bar (and Space
/// status strip when a Space is open), keeping every item clear of hardware camera occlusions.
struct FamiliarTopBarLayout: Equatable {
    /// Unified single-row top bar frame in screen coordinates (clear of camera occlusions).
    let barRect: CGRect
    /// Extra vertical height to reserve below `safe.top` for the top bar (0 when inline inside `safe.top`).
    let contentTopPadding: CGFloat
    /// Total height of the top chrome background from `y = 0` to the hairline divider above content.
    let headerBackgroundHeight: CGFloat
    /// Left-aligned time + battery strip frame used when a Space is open.
    let spaceStatusRect: CGRect
    /// Extra vertical height to reserve below `safe.top` for the Space status strip (0 when inside `safe.top`).
    let spaceStatusTopPadding: CGFloat
}

enum FamiliarDuoLayoutMetrics {
    static let sidebarWidth: CGFloat = 248
    static let accessibilitySidebarWidth: CGFloat = 300
    static let minimumContentWidthBesideSidebar: CGFloat = 400
    static let appRailWidth: CGFloat = 64
    static let topBarHeight: CGFloat = 44
    static let statusStripHeight: CGFloat = 24
    static let statusOcclusionGap: CGFloat = 10
    /// Fallback right-edge camera clearance on Duo poses when `reservedRegions` omits the corner camera
    /// (e.g. while the system status bar is hidden on the inner display or before first layout).
    static let topRightCameraFallbackInset: CGFloat = 86
    static let compactTopOffset: CGFloat = 6
    static let compactBottomPadding: CGFloat = 4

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

    /// True on every iPhone Duo pose: Familiar moves the right vertical bar / rail into a single
    /// inline horizontal top row so the main screen gets the full width.
    static func usesTopHorizontalBar(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        isPad: Bool
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
    }

    /// True on every iPhone Duo pose so Familiar hides the system status bar (both the 84 pt side
    /// column on folded/landscape and the top-right status cluster on unfolded upright) and draws
    /// its unified inline top row with time + battery on the left, clear of the top-right camera.
    static func hidesSystemSideColumn(
        traits: ChatDisplayTraits,
        hingeStatus: FamiliarHingeStatus,
        isPad: Bool
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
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

    /// Resolves the unified single-row top bar and standalone Space status strip in screen coordinates,
    /// placing them inside `safe.top` whenever a top camera band exists and clamping away from every
    /// overlapping hardware occlusion (such as the Duo's top-right camera, or top-left in folded landscape).
    static func topBarLayout(
        screen: CGSize,
        safe: EdgeInsets,
        occlusions: [CGRect] = [],
        isLandscape: Bool = false
    ) -> FamiliarTopBarLayout {
        let barFitsInSafeTop = safe.top >= topBarHeight + 10
        let barY: CGFloat
        let contentTopPadding: CGFloat
        let headerBackgroundHeight: CGFloat

        if barFitsInSafeTop {
            if let topCutout = occlusions.first(where: { $0.minY < safe.top && $0.maxY > 0 }) {
                let centered = (topCutout.midY - topBarHeight / 2).rounded()
                barY = min(max(6, centered), max(6, safe.top - topBarHeight - 6))
            } else {
                barY = max(6, ((safe.top - topBarHeight) / 2).rounded())
            }
            contentTopPadding = 0
            headerBackgroundHeight = safe.top
        } else {
            barY = max(safe.top, compactTopOffset)
            headerBackgroundHeight = barY + topBarHeight + compactBottomPadding
            contentTopPadding = max(0, headerBackgroundHeight - safe.top)
        }

        let barRect = horizontalBandRect(
            y: barY,
            height: topBarHeight,
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            applyTopRightCameraFallback: true
        )

        let stripFitsInSafeTop = safe.top >= statusStripHeight + 6
        let stripY: CGFloat
        let spaceStatusTopPadding: CGFloat
        if stripFitsInSafeTop {
            if let topCutout = occlusions.first(where: { $0.minY < safe.top && $0.maxY > 0 }) {
                let centered = (topCutout.midY - statusStripHeight / 2).rounded()
                stripY = min(max(4, centered), max(4, safe.top - statusStripHeight - 4))
            } else {
                stripY = max(4, ((safe.top - statusStripHeight) / 2).rounded())
            }
            spaceStatusTopPadding = 0
        } else {
            stripY = max(safe.top, 4)
            spaceStatusTopPadding = max(0, (stripY + statusStripHeight + 2) - safe.top)
        }
        let spaceStatusRect = horizontalBandRect(
            y: stripY,
            height: statusStripHeight,
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            applyTopRightCameraFallback: true
        )

        return FamiliarTopBarLayout(
            barRect: barRect,
            contentTopPadding: contentTopPadding,
            headerBackgroundHeight: headerBackgroundHeight,
            spaceStatusRect: spaceStatusRect,
            spaceStatusTopPadding: spaceStatusTopPadding
        )
    }

    private static func horizontalBandRect(
        y: CGFloat,
        height: CGFloat,
        screen: CGSize,
        safe: EdgeInsets,
        occlusions: [CGRect],
        applyTopRightCameraFallback: Bool
    ) -> CGRect {
        var minX = safe.leading
        var maxX = max(minX, screen.width - safe.trailing)
        var matchedCutout = false

        for cutout in occlusions where cutout.minY < (y + height) && cutout.maxY > y {
            matchedCutout = true
            if cutout.midX >= screen.width / 2 {
                maxX = min(maxX, cutout.minX - statusOcclusionGap)
            } else {
                minX = max(minX, cutout.maxX + statusOcclusionGap)
            }
        }

        if !matchedCutout && applyTopRightCameraFallback {
            maxX = min(maxX, screen.width - topRightCameraFallbackInset)
        }

        return CGRect(x: minX, y: y, width: max(0, maxX - minX), height: height)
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

/// Inline time + battery indicator grouped tightly together on the left (clear of any top-right camera).
struct FamiliarClockAndBattery: View {
    @StateObject private var battery = FamiliarBatteryMonitor()

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: 6) {
                Text(context.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                    .foregroundStyle(.white.opacity(0.92))
                if let level = battery.level {
                    HStack(spacing: 3) {
                        Image(systemName: battery.symbol)
                            .foregroundStyle(level < 0.2 && !battery.charging ? Color.red : Color.white.opacity(0.82))
                        Text(level, format: .percent.precision(.fractionLength(0)))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
            }
            .font(.system(size: 13, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("familiar.status.strip")
        }
    }
}

/// Standalone left-aligned time + battery strip shown above open Spaces when the system status bar is hidden.
struct FamiliarStatusStrip: View {
    var body: some View {
        HStack(spacing: 0) {
            FamiliarClockAndBattery()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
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

    /// Returns hardware camera / sensor occlusion rects converted to screen coordinates (matching
    /// `FamiliarTopBarLayout`), because `GeometryProxy.reservedRegions` reports frames in local coordinates.
    static func screenOcclusions(in geometry: GeometryProxy) -> [CGRect] {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            let safe = geometry.safeAreaInsets
            return geometry
                .reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed)
                .map { $0.frame.offsetBy(dx: safe.leading, dy: safe.top) }
        }
        #endif
        return []
    }
}

// MARK: - Duo Vertical Bar Disabler & Unified Inline Top Bar

/// Disables the iPhone Duo's system vertical bar and hides navigation/bottom bars so Familiar
/// reclaims the full screen width and renders its own single-row inline top bar cleanly.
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

/// Single-row horizontal top bar for iPhone Duo: menu/sidebar button + left-aligned time & battery
/// (clear of the top-right camera) + Voice / New Space / Settings action capsule. Tabs are omitted
/// because all Duo poses support swiping right from the left (or tapping the menu button).
struct FamiliarTopBar: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isUnfolded: Bool
    let isSidebarOpen: Bool
    let showsInlineClockAndBattery: Bool
    let barWidth: CGFloat
    let onToggleNavigation: () -> Void

    private var showsInlineStatus: Bool { barWidth >= 520 }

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
            serverName: remote.servers.selected?.name,
            connectionState: remote.connectionState,
            routeLabel: remote.isUsingFallbackRemote ? remote.routeLabel : nil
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
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .overlay(alignment: .topTrailing) {
                        if !isSidebarOpen {
                            FamiliarRailBadge(count: store.suggestions.count)
                        }
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isUnfolded
                    ? (isSidebarOpen ? "Hide Navigation" : "Show Navigation")
                    : "Open Navigation"
            )
            .accessibilityIdentifier(isUnfolded ? "familiar.duo.sidebar" : "familiar.duo.menu")

            if showsInlineClockAndBattery {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    FamiliarClockAndBattery()
                }
            }

            if showsInlineStatus {
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 4)
            }

            Spacer(minLength: 6)

            HStack(spacing: 2) {
                if store.selectedTab == .home,
                   let activeID = store.activeAgentID,
                   let activeAgent = remote.agents.first(where: { $0.id == activeID }) {
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        store.editingAgent = activeAgent
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit \(activeAgent.name) profile")
                    .accessibilityIdentifier("familiar.duo.editAgent")
                } else if store.selectedTab == .home, remote.supportsSpecialistAgents || !remote.agents.isEmpty {
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        store.showingRuleLibrary = true
                    } label: {
                        Image(systemName: "book.closed")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Shared Rule Library")
                    .accessibilityIdentifier("familiar.duo.ruleLibrary")
                }

                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(remote.isConfigured ? .white : .white.opacity(0.35))
                        .frame(width: 32, height: 32)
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
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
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
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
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
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                .offset(x: 4, y: -3)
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
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    mainFeedButton
                    tabsSection
                    agentsSection
                    pinnedSpacesSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showsFooterSettings {
                settingsFooter
            }
        }
        .frame(width: placement == .drawer ? nil : sidebarWidth)
        .frame(maxWidth: placement == .drawer ? .infinity : nil, maxHeight: .infinity)
        .background(Color(red: 0.07, green: 0.078, blue: 0.115), ignoresSafeAreaEdges: .all)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
        .accessibilityIdentifier(placement == .drawer ? "familiar.drawer" : "familiar.sidebar")
    }

    private var mainFeedButton: some View {
        Button {
            guard CantripSwipeTaps.allowsTap() else { return }
            store.selectAgent(nil)
            if placement == .drawer { onDismiss() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                    .frame(width: 34, height: 34)
                    .background(Color(red: 0.96, green: 0.76, blue: 0.42).opacity(0.16), in: Circle())
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("Main Feed")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(remote.agents.isEmpty
                         ? "Personal companion"
                         : "Personal orchestrator · \(remote.agents.count) agent\(remote.agents.count == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        .lineLimit(1)
                }
                Spacer()
                Circle()
                    .fill(remote.isConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(remote.isConnected ? "Connected" : "Reconnecting")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(store.activeAgentID == nil && store.selectedTab == .home ? FamiliarAtmosphereTheme.pillActiveFill(.dark) : Color.white.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(store.activeAgentID == nil && store.selectedTab == .home ? FamiliarAtmosphereTheme.accentViolet.opacity(0.50) : CantripHomeTheme.cardBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .accessibilityIdentifier("familiar.menu.mainFeed")
    }

    private var tabsSection: some View {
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
                        if tab == .home && !store.suggestions.isEmpty {
                            Text("\(store.suggestions.count)")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(FamiliarAtmosphereTheme.accentAmber, in: Capsule())
                                .foregroundStyle(.black)
                        } else if tab == .spaces && !store.spaces.isEmpty {
                            Text("\(store.spaces.count)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(CantripHomeTheme.timestampText)
                        }
                    }
                    .foregroundStyle(store.selectedTab == tab ? Color.white : CantripHomeTheme.sectionHeaderText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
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
    }

    @ViewBuilder
    private var agentsSection: some View {
        if remote.supportsSpecialistAgents || !remote.agents.isEmpty {
            Divider().overlay(Color.white.opacity(0.08)).padding(.vertical, 4)
            CantripAgentsSectionView(
                agents: remote.agents,
                agentSessions: remote.agentSessions,
                selectedAgentID: store.activeAgentID,
                defaultExpanded: true,
                storageKey: "familiar.agents.expanded",
                compactCardChrome: false,
                showsRuleCountInSubtitle: false,
                onSelectAgent: { id in
                    store.selectAgent(id)
                    if placement == .drawer { onDismiss() }
                },
                onEditAgent: { agent in
                    if placement == .drawer { onDismiss() }
                    store.editingAgent = agent
                },
                onOpenRuleLibrary: {
                    if placement == .drawer { onDismiss() }
                    store.showingRuleLibrary = true
                },
                onNewAgent: {
                    if placement == .drawer { onDismiss() }
                    store.showingAgentCreator = true
                }
            )
            .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private var pinnedSpacesSection: some View {
        if !store.pinnedSpaces.isEmpty {
            Divider().overlay(Color.white.opacity(0.08)).padding(.vertical, 8)
            Text("PINNED SPACES")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                .padding(.horizontal, 16)
                .padding(.bottom, 2)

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

    private var settingsFooter: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().overlay(Color.white.opacity(0.08))
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                if placement == .drawer { onDismiss() }
                store.showingSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("familiar.menu.settings")
        }
    }
}
