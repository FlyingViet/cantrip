import ObjectiveC
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The iPhone Duo's one navigation bar on the screen's edge, in every pose, always open, holding only
/// actions: the tab list (folded) or sidebar toggle (unfolded), Settings, View Mac and the menu. Home's
/// sections (Chat, Tasks, Artifacts, Builds) are in the left menu (`CantripDuoSidebar`): the sidebar
/// unfolded, and the tab drawer's panel in every pose.
struct CantripDuoBarItems {
    /// The sidebar toggle (unfolded) or the Tabs button (folded).
    var leading: AnyView?
    var settings: AnyView
    var mac: AnyView?
    var menu: AnyView
}

/// Which items the system's vertical bar holds; the toolbar is rebuilt when it changes (posture,
/// Home or a tab, View Mac).
struct CantripDuoBarLayout: Hashable {
    let toolbar: ChatToolbarLayout
    let hasLeading: Bool
    let hasMac: Bool
}

/// The bar in the system's vertical bar (folded, and unfolded on its side): one group of items at
/// the bottom of the bar, always shown. The system draws it; when the bar is short, Settings, View Mac
/// and the menu move into its overflow (…) before the tab list or sidebar toggle.
struct CantripDuoVerticalBar: ViewModifier {
    let items: CantripDuoBarItems

    func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            content
                .toolbar { toolbarItems }
                .toolbar(.visible, for: .bottomBar)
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
        if let leading = items.leading {
            ToolbarItem(placement: .bottomBar) { leading.environment(\.cantripSystemBarItem, true) }
                .axisBehavior(.verticalPreferred)
        }
        ToolbarItem(placement: .bottomBar) { items.settings.environment(\.cantripSystemBarItem, true) }
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.low)
        if let mac = items.mac {
            ToolbarItem(placement: .bottomBar) { mac.environment(\.cantripSystemBarItem, true) }
                .axisBehavior(.verticalPreferred)
                .visibilityPriority(.low)
        }
        ToolbarItem(placement: .bottomBar) { items.menu.environment(\.cantripSystemBarItem, true) }
            .axisBehavior(.verticalPreferred)
            .visibilityPriority(.low)
    }
    #endif
}

// MARK: - Unified Full-Width iPhone Duo Inline Top Bar (Matches Familiar)

/// Screen-edge display corner radii (from `GeometryProxy.containerCornerInsets` on iOS 26+),
/// used to keep top-bar and Space header buttons clear of physical curved display corners.
struct CantripDuoCornerInsets: Equatable, Sendable {
    var topLeading: CGSize = .zero
    var topTrailing: CGSize = .zero
    var bottomLeading: CGSize = .zero
    var bottomTrailing: CGSize = .zero

    static let zero = CantripDuoCornerInsets()

    #if os(iOS)
    init(from corners: RectangleCornerInsets) {
        self.topLeading = corners.topLeading
        self.topTrailing = corners.topTrailing
        self.bottomLeading = corners.bottomLeading
        self.bottomTrailing = corners.bottomTrailing
    }
    #endif

    init(
        topLeading: CGSize = .zero,
        topTrailing: CGSize = .zero,
        bottomLeading: CGSize = .zero,
        bottomTrailing: CGSize = .zero
    ) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }
}

/// Resolved screen-coordinate frames for Cantrip's single-row inline Duo top bar (and compact Space
/// status strip + Space header insets when a Space is open), keeping every item clear of hardware
/// camera occlusions and curved screen corners.
struct CantripDuoTopBarLayout: Equatable {
    /// Unified single-row top bar frame in screen coordinates (clear of camera occlusions & corners).
    let barRect: CGRect
    /// Extra vertical height to reserve below `safe.top` for the top bar (0 when inline inside `safe.top`).
    let contentTopPadding: CGFloat
    /// Total height of the top chrome background from `y = 0` to the hairline divider above content.
    let headerBackgroundHeight: CGFloat
    /// Left-aligned time + battery strip frame used when a Space is open.
    let spaceStatusRect: CGRect
    /// Extra vertical height to reserve below `safe.top` for the Space status strip (0 when inside `safe.top`).
    let spaceStatusTopPadding: CGFloat
    /// Horizontal leading inset for an open Space's inline header bar (clears left corners & left cameras).
    let spaceHeaderLeadingInset: CGFloat
    /// Horizontal trailing inset for an open Space's inline header bar (clears right corners & right cameras).
    let spaceHeaderTrailingInset: CGFloat
}

enum CantripDuoLayoutMetrics {
    static let topBarHeight: CGFloat = 44
    static let statusStripHeight: CGFloat = 24
    static let statusOcclusionGap: CGFloat = 10
    /// Fallback right-edge camera clearance on Duo poses when `reservedRegions` omits the corner camera
    /// (e.g. while the system status bar is hidden on the inner display or before first layout).
    static let topRightCameraFallbackInset: CGFloat = 86
    static let compactTopOffset: CGFloat = 8
    static let compactBottomPadding: CGFloat = 4
    static let cornerClearanceMargin: CGFloat = 4
    /// Compact breathing room above the slide-out drawer when the system status bar is hidden
    /// and no hardware camera occlusion or curved corner intersects the panel's horizontal span.
    static let drawerCompactTopInset: CGFloat = 4

    /// Computes the top content inset for a full-height slide-out drawer (`CantripTabDrawer`).
    ///
    /// - When `reclaimsUnusedTopSafeArea` is false (standard iPhone with status bar / Dynamic Island,
    ///   or iPad), the drawer keeps the system's full `safe.top`.
    /// - When `reclaimsUnusedTopSafeArea` is true (iPhone Duo poses where the system status bar is
    ///   hidden, such as folded portrait where `safe.top == 82` only because of the top-right camera
    ///   cutout), the drawer reclaims that empty top band whenever the panel's horizontal span
    ///   stays clear of every top hardware camera occlusion and large curved display corner.
    static func drawerTopInset(
        reclaimsUnusedTopSafeArea: Bool,
        safe: EdgeInsets,
        screen: CGSize,
        panelWidth: CGFloat,
        isRightToLeft: Bool = false,
        occlusions: [CGRect] = [],
        corners: CantripDuoCornerInsets = .zero
    ) -> CGFloat {
        guard reclaimsUnusedTopSafeArea, safe.top > 0 else {
            return max(0, safe.top)
        }
        let clampedPanelWidth = min(max(0, panelWidth), screen.width)
        let panelMinX = isRightToLeft
            ? max(0, screen.width - safe.trailing - clampedPanelWidth)
            : max(0, safe.leading)
        let panelMaxX = isRightToLeft
            ? max(panelMinX, screen.width - safe.trailing)
            : min(screen.width, panelMinX + clampedPanelWidth)

        let topBandMaxY = max(safe.top, topBarHeight)
        let hitsOcclusion = occlusions.contains { cutout in
            cutout.minY < topBandMaxY
                && cutout.maxY > 0
                && cutout.maxX > panelMinX
                && cutout.minX < panelMaxX
        }
        if hitsOcclusion {
            return safe.top
        }

        let leadingCorner = isRightToLeft ? corners.topTrailing : corners.topLeading
        let trailingCorner = isRightToLeft ? corners.topLeading : corners.topTrailing
        let hasCornerMetadata = leadingCorner != .zero || trailingCorner != .zero
            || corners.bottomLeading != .zero || corners.bottomTrailing != .zero
        if occlusions.isEmpty {
            if isRightToLeft && !hasCornerMetadata {
                return safe.top
            }
            if screen.width > screen.height && safe.top >= topBarHeight && !hasCornerMetadata {
                return safe.top
            }
            if !isRightToLeft && panelMaxX > screen.width - topRightCameraFallbackInset && !hasCornerMetadata {
                return safe.top
            }
        }

        if leadingCorner.width > 20 && leadingCorner.height > 20 {
            return safe.top
        }
        let touchesOppositeCorner = isRightToLeft
            ? (trailingCorner.width > 20 && panelMinX < trailingCorner.width)
            : (trailingCorner.width > 20 && panelMaxX > screen.width - trailingCorner.width)
        if touchesOppositeCorner && trailingCorner.height > 20 {
            return safe.top
        }

        return min(safe.top, drawerCompactTopInset)
    }

    /// Horizontal inset needed at vertical offset `y` from the top edge so controls never clip
    /// into a physical rounded screen corner of radii `(corner.width, corner.height)`.
    static func topCornerHorizontalInset(y: CGFloat, corner: CGSize, margin: CGFloat = cornerClearanceMargin) -> CGFloat {
        let rx = max(0, corner.width)
        let ry = max(0, corner.height)
        guard rx > 12, ry > 12, y < ry else { return 0 }
        let dy = max(0, ry - y)
        let ratio = min(1, dy / ry)
        let curveCut = rx * (1 - sqrt(max(0, 1 - ratio * ratio)))
        return curveCut > 1 ? (curveCut + margin).rounded(.up) : 0
    }

    /// Merges observed `ChatDisplayTraits` with `CantripHingeStatus` and window dimensions so Duo
    /// posture resolves cleanly even when `.toolbarVerticalBehavior(.disabled)` causes `verticalBarEdge`
    /// to read `.unspecified`.
    static func effectiveTraits(
        displayTraits: ChatDisplayTraits,
        hingeStatus: CantripHingeStatus,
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

    /// True whenever Cantrip is running on an iPhone Duo (keyed off hinge/fold state so disabling
    /// the vertical bar never causes a feedback loop when `verticalBarEdge` turns `.unspecified`).
    static func isDuoDevice(
        traits: ChatDisplayTraits,
        hingeStatus: CantripHingeStatus,
        isPad: Bool
    ) -> Bool {
        guard !isPad else { return false }
        return hingeStatus != .none || traits.hasVerticalBar || traits.isFolded || traits.isHingeOpen
    }

    /// True on every iPhone Duo pose: Cantrip replaces the right vertical column / right app rail
    /// with a single inline horizontal top row so the main screen expands to 100% full width.
    static func usesTopHorizontalBar(
        traits: ChatDisplayTraits,
        hingeStatus: CantripHingeStatus,
        isPad: Bool
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
    }

    /// True on every iPhone Duo pose so Cantrip hides the system status bar (both the 84 pt right
    /// side column on folded/landscape and the top-right cluster on unfolded upright) and draws its
    /// unified inline top row with time + battery grouped on the left, clear of the top-right camera.
    static func hidesSystemSideColumn(
        traits: ChatDisplayTraits,
        hingeStatus: CantripHingeStatus,
        isPad: Bool
    ) -> Bool {
        isDuoDevice(traits: traits, hingeStatus: hingeStatus, isPad: isPad)
    }

    /// Resolves the unified single-row top bar, standalone Space status strip, and Space header insets
    /// in screen coordinates, placing them inside `safe.top` whenever a top camera band exists and
    /// clamping away from every overlapping hardware camera occlusion AND curved display corner.
    static func topBarLayout(
        screen: CGSize,
        safe: EdgeInsets,
        occlusions: [CGRect] = [],
        corners: CantripDuoCornerInsets = .zero,
        isLandscape: Bool = false
    ) -> CantripDuoTopBarLayout {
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

        // Folded landscape rotated with camera at bottom-right has a flat hinge on top (small top corners,
        // large bottom-trailing corner + bottom safe inset): don't waste 86pt on the top-right there.
        let cameraConfirmedAtBottom = corners.topTrailing.width > 0
            && corners.topTrailing.width <= 16
            && corners.bottomTrailing.width >= 50
        let applyTopRightFallback = !cameraConfirmedAtBottom

        let barRect = horizontalBandRect(
            y: barY,
            height: topBarHeight,
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            corners: corners,
            applyTopRightCameraFallback: applyTopRightFallback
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
            stripY = max(safe.top, 8)
            spaceStatusTopPadding = max(0, (stripY + statusStripHeight + 2) - safe.top)
        }
        let spaceStatusRect = horizontalBandRect(
            y: stripY,
            height: statusStripHeight,
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            corners: corners,
            applyTopRightCameraFallback: applyTopRightFallback
        )

        // Compute exact leading/trailing clearance for the open Space header bar directly against its
        // actual vertical band `[spaceHeaderY, spaceHeaderY + topBarHeight]`, so tall camera columns
        // (e.g. Folded Portrait y=0..174, Unfolded Landscape y=0..124, Unfolded Upright 144pt wide)
        // and top-left cameras (Folded Landscape) never cover Back or the trailing Space actions.
        let spaceHeaderY = safe.top + spaceStatusTopPadding
        let spaceHeaderRect = horizontalBandRect(
            y: spaceHeaderY,
            height: topBarHeight,
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            corners: corners,
            applyTopRightCameraFallback: applyTopRightFallback && safe.top < 60
        )
        let rawSpaceLeading = max(0, spaceHeaderRect.minX - safe.leading)
        // Align `< Back` cleanly with the top-left status strip & sidebar toggle on large curved corners.
        let spaceHeaderLeadingInset = corners.topLeading.width >= 30
            ? max(rawSpaceLeading, max(0, spaceStatusRect.minX - safe.leading))
            : rawSpaceLeading
        let spaceHeaderTrailingInset = max(0, (screen.width - safe.trailing) - spaceHeaderRect.maxX)

        return CantripDuoTopBarLayout(
            barRect: barRect,
            contentTopPadding: contentTopPadding,
            headerBackgroundHeight: headerBackgroundHeight,
            spaceStatusRect: spaceStatusRect,
            spaceStatusTopPadding: spaceStatusTopPadding,
            spaceHeaderLeadingInset: spaceHeaderLeadingInset,
            spaceHeaderTrailingInset: spaceHeaderTrailingInset
        )
    }

    /// Reads the physical screen corner insets reported by iOS 26+ `GeometryProxy.containerCornerInsets`.
    static func cornerInsets(in geometry: GeometryProxy) -> CantripDuoCornerInsets {
        #if os(iOS)
        return CantripDuoCornerInsets(from: geometry.containerCornerInsets)
        #else
        return .zero
        #endif
    }

    /// Returns hardware camera / sensor occlusion rects converted to screen coordinates (matching
    /// `CantripDuoTopBarLayout`), because `GeometryProxy.reservedRegions` reports frames in local coordinates.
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

    private static func horizontalBandRect(
        y: CGFloat,
        height: CGFloat,
        screen: CGSize,
        safe: EdgeInsets,
        occlusions: [CGRect],
        corners: CantripDuoCornerInsets,
        applyTopRightCameraFallback: Bool
    ) -> CGRect {
        let leadingCorner = topCornerHorizontalInset(y: y, corner: corners.topLeading)
        let trailingCorner = topCornerHorizontalInset(y: y, corner: corners.topTrailing)
        var minX = max(safe.leading, leadingCorner)
        var maxX = max(minX, screen.width - max(safe.trailing, trailingCorner))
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
            maxX = min(maxX, screen.width - max(topRightCameraFallbackInset, trailingCorner))
        }

        return CGRect(x: minX, y: y, width: max(0, maxX - minX), height: height)
    }
}

extension EnvironmentValues {
    /// True when Cantrip renders its unified full-width inline horizontal top bar on iPhone Duo.
    @Entry var cantripDuoTopBar = false
    /// Leading corner/camera clearance for an open Space's header bar on iPhone Duo.
    @Entry var cantripDuoSpaceLeadingInset: CGFloat = 0
    /// Trailing corner/camera clearance for an open Space's header bar on iPhone Duo.
    @Entry var cantripDuoSpaceTrailingInset: CGFloat = 0
}

/// Observes the Duo hinge status via iOS 27.1+ `onHingeChange` and remembers Duo hardware across launches.
struct CantripDuoHingeObserver: ViewModifier {
    @AppStorage("cantrip.device.hasHinge") private var rememberedHinge = false
    @State private var status: CantripHingeStatus?
    var onChange: (CantripHingeStatus) -> Void = { _ in }

    private var resolved: CantripHingeStatus {
        status ?? (rememberedHinge ? .unknown : .none)
    }

    func body(content: Content) -> some View {
        observing(content)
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

/// Disables the iPhone Duo's system vertical bar and hides bottom bars so Cantrip reclaims 100%
/// screen width and renders its single-row inline top bar cleanly.
struct CantripDuoDisableVerticalBar: ViewModifier {
    let disabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *), disabled {
            content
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

/// Hides the iPhone Duo's 84 pt vertical status column and top-right status cluster so Cantrip's
/// main screen expands to 100% full width with left-aligned time + battery inline in its top bar.
@MainActor
enum CantripDuoSystemBars {
    private static var statusBarHidden = false

    static func setStatusBarHidden(_ hidden: Bool) {
        statusBarHidden = hidden
        #if os(iOS) && canImport(UIKit)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                guard let root = window.rootViewController else { continue }
                CantripRootControllerPatch.orBool(
                    #selector(getter: UIViewController.prefersStatusBarHidden),
                    on: type(of: root)
                ) {
                    MainActor.assumeIsolated { CantripDuoSystemBars.statusBarHidden }
                }
                root.setNeedsStatusBarAppearanceUpdate()
            }
        }
        #endif
    }
}

#if os(iOS) && canImport(UIKit)
@MainActor
private enum CantripRootControllerPatch {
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

/// Inline time + battery indicator grouped tightly on the left (clear of any top-right camera).
struct CantripDuoClockAndBattery: View {
    var compact = false
    @StateObject private var battery = CantripDuoBatteryMonitor()

    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: compact ? 4 : 6) {
                Text(context.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                    .foregroundStyle(.white.opacity(0.92))
                if let level = battery.level {
                    HStack(spacing: compact ? 2 : 3) {
                        Image(systemName: battery.symbol)
                            .foregroundStyle(level < 0.2 && !battery.charging ? Color.red : Color.white.opacity(0.82))
                        Text(level, format: .percent.precision(.fractionLength(0)))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
            }
            .font(.system(size: compact ? 11.5 : 13, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("cantrip.duo.statusStrip")
        }
    }
}

/// Standalone left-aligned time + battery strip shown above open Spaces when the system status bar is hidden.
struct CantripDuoStatusStrip: View {
    var hasLeadingCornerInset = false

    var body: some View {
        HStack(spacing: 0) {
            CantripDuoClockAndBattery()
            Spacer(minLength: 0)
        }
        .padding(.leading, hasLeadingCornerInset ? 6 : 14)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

@MainActor
private final class CantripDuoBatteryMonitor: ObservableObject {
    @Published private(set) var level: Double?
    @Published private(set) var charging = false
    private var observers: [NSObjectProtocol] = []

    init() {
        #if os(iOS) && canImport(UIKit)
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
        #if os(iOS) && canImport(UIKit)
        let device = UIDevice.current
        level = device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil
        charging = device.batteryState == .charging || device.batteryState == .full
        #endif
    }
}

/// Single-row inline horizontal top bar for Cantrip on iPhone Duo: left = menu/sidebar toggle (with
/// working/input badge) + status dot + left-aligned time & battery (clear of corners & cameras);
/// middle = compact mascot / tab / section title; right = compact action capsule matching desktop
/// chrome, automatically sized and clipped clear of hardware corners and cameras.
struct CantripDuoTopBar<TitleContent: View, Auxiliary: View, CapsuleActions: View>: View {
    let isUnfolded: Bool
    let isSidebarOpen: Bool
    let workingCount: Int
    let inputCount: Int
    var waitingCount: Int = 0
    let statusColor: Color
    let showsInlineClockAndBattery: Bool
    let isNavigationEnabled: Bool
    var barWidth: CGFloat = 600
    var hasLeadingCornerInset: Bool = false
    let onToggleNavigation: () -> Void
    @ViewBuilder var title: () -> TitleContent
    @ViewBuilder var auxiliary: () -> Auxiliary
    @ViewBuilder var capsuleActions: () -> CapsuleActions

    private var isCompactWidth: Bool { barWidth > 0 && barWidth < 430 }

    var body: some View {
        HStack(spacing: isCompactWidth ? 5 : 8) {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                onToggleNavigation()
            } label: {
                Image(systemName: isUnfolded ? "sidebar.left" : "line.3.horizontal")
                    .symbolVariant(isUnfolded && isSidebarOpen ? .fill : .none)
                    .font(.system(size: isCompactWidth ? 13 : 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: isCompactWidth ? 30 : 34, height: isCompactWidth ? 30 : 34)
                    .background(CantripHomeTheme.toolbarPillFill(for: .dark), in: Circle())
                    .overlay(Circle().strokeBorder(CantripHomeTheme.toolbarPillBorder(for: .dark), lineWidth: 1))
                    .overlay(alignment: .topTrailing) {
                        if !isSidebarOpen {
                            CantripTabsBadge(workingCount: workingCount, inputCount: inputCount, waitingCount: waitingCount)
                        }
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!isNavigationEnabled)
            .accessibilityLabel(
                isUnfolded
                    ? (isSidebarOpen ? "Hide Sidebar" : "Show Sidebar")
                    : "Tabs"
            )
            .accessibilityValue(
                isSidebarOpen ? "" : CantripTabsBadge.accessibilityValue(
                    workingCount: workingCount,
                    inputCount: inputCount,
                    waitingCount: waitingCount
                )
            )
            .accessibilityIdentifier(isUnfolded ? "duo.rail.sidebar" : "home.tabs")

            if showsInlineClockAndBattery {
                HStack(spacing: isCompactWidth ? 5 : 7) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    CantripDuoClockAndBattery(compact: isCompactWidth)
                }
            }

            title()
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(-1)

            auxiliary()

            HStack(spacing: isCompactWidth ? 1 : 2) {
                capsuleActions()
            }
            .padding(.horizontal, isCompactWidth ? 3 : 4)
            .padding(.vertical, 2)
            .background(CantripHomeTheme.toolbarPillFill(for: .dark), in: Capsule())
            .overlay(Capsule().strokeBorder(CantripHomeTheme.toolbarPillBorder(for: .dark), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.leading, hasLeadingCornerInset ? 4 : (isCompactWidth ? 8 : 12))
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Cantrip navigation bar")
        .accessibilityIdentifier("cantrip.duo.topBar")
    }
}

