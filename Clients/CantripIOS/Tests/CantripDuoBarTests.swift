import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// The iPhone Duo's one navigation bar: always open with only actions (Home's sections are in the
/// left menu), and the app-drawn rail (unfolded upright).
@MainActor
final class CantripDuoBarTests: XCTestCase {
    func testEveryDuoPoseHasTheBarAndNoHomeBottomBar() {
        XCTAssertTrue(ChatDisplayTraits(hasVerticalBar: true, isFolded: true).hasDuoBar, "Folded")
        XCTAssertTrue(ChatDisplayTraits(hasVerticalBar: false, isFolded: true).hasDuoBar, "Folded with vertical bar disabled")
        XCTAssertTrue(ChatDisplayTraits(hasVerticalBar: true, isLandscape: true, isFolded: true).hasDuoBar, "Folded on its side")
        XCTAssertTrue(ChatDisplayTraits(hasVerticalBar: true, isHingeOpen: true).hasDuoBar, "Unfolded on its side")
        XCTAssertTrue(ChatDisplayTraits(isHingeOpen: true).hasDuoBar, "Unfolded upright")
        XCTAssertFalse(ChatDisplayTraits().hasDuoBar, "Other iPhones keep Home's bottom bar and the menu's Settings")
        XCTAssertFalse(ChatDisplayTraits(isFolded: true, allowsSidebarLayout: false).hasDuoBar, "iPad keeps split view")
    }

    func testDuoLayoutMetricsAcrossAllPosesAndCameraOcclusions() {
        // Effective traits survive `.toolbarVerticalBehavior(.disabled)` where hasVerticalBar reads false.
        let folded = CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .closed,
            windowSize: CGSize(width: 466, height: 678),
            isPad: false
        )
        XCTAssertTrue(folded.isFolded)
        XCTAssertFalse(folded.isUnfoldedDuo)
        XCTAssertTrue(folded.hasDuoBar)
        XCTAssertTrue(CantripDuoLayoutMetrics.usesTopHorizontalBar(traits: folded, hingeStatus: .closed, isPad: false))
        XCTAssertTrue(CantripDuoLayoutMetrics.hidesSystemSideColumn(traits: folded, hingeStatus: .closed, isPad: false))

        let unfoldedLandscape = CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .open,
            windowSize: CGSize(width: 951, height: 669),
            isPad: false
        )
        XCTAssertTrue(unfoldedLandscape.isUnfoldedDuo)
        XCTAssertTrue(unfoldedLandscape.isLandscape)
        XCTAssertTrue(CantripDuoLayoutMetrics.usesTopHorizontalBar(traits: unfoldedLandscape, hingeStatus: .open, isPad: false))

        let unfoldedUpright = CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .open,
            windowSize: CGSize(width: 669, height: 951),
            isPad: false
        )
        XCTAssertTrue(unfoldedUpright.isUnfoldedDuo)
        XCTAssertFalse(unfoldedUpright.isLandscape)
        XCTAssertTrue(CantripDuoLayoutMetrics.hidesSystemSideColumn(traits: unfoldedUpright, hingeStatus: .open, isPad: false))

        // Regular iPhone and iPad do not enable the Duo top bar or hide system status bars.
        let regularPhone = CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .none,
            windowSize: CGSize(width: 393, height: 852),
            isPad: false
        )
        XCTAssertFalse(CantripDuoLayoutMetrics.usesTopHorizontalBar(traits: regularPhone, hingeStatus: .none, isPad: false))
        XCTAssertFalse(CantripDuoLayoutMetrics.hidesSystemSideColumn(traits: regularPhone, hingeStatus: .none, isPad: false))

        let pad = CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .none,
            windowSize: CGSize(width: 1024, height: 768),
            isPad: true
        )
        XCTAssertFalse(CantripDuoLayoutMetrics.usesTopHorizontalBar(traits: pad, hingeStatus: .none, isPad: true))

        // 1. Folded portrait (safe.top = 82, top-right camera): fits inline inside safe.top and stays left of camera.
        let foldedCamera = CGRect(x: 384, y: 0, width: 82, height: 82)
        let foldedBar = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 466, height: 678),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 20, trailing: 0),
            occlusions: [foldedCamera],
            isLandscape: false
        )
        XCTAssertEqual(foldedBar.contentTopPadding, 0)
        XCTAssertEqual(foldedBar.headerBackgroundHeight, 82)
        XCTAssertLessThan(foldedBar.barRect.maxX, foldedCamera.minX)
        XCTAssertLessThan(foldedBar.spaceStatusRect.maxX, foldedCamera.minX)

        // 2. Top-right camera fallback clears 86 pt even when occlusions are omitted while status bar is hidden.
        let fallbackFolded = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 466, height: 678),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 20, trailing: 0),
            occlusions: [],
            isLandscape: false
        )
        XCTAssertLessThanOrEqual(fallbackFolded.barRect.maxX, 466 - CantripDuoLayoutMetrics.topRightCameraFallbackInset)

        let fallbackUpright = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 669, height: 951),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [],
            isLandscape: false
        )
        XCTAssertGreaterThanOrEqual(fallbackUpright.barRect.minY, CantripDuoLayoutMetrics.compactTopOffset)
        XCTAssertLessThanOrEqual(fallbackUpright.barRect.maxX, 669 - CantripDuoLayoutMetrics.topRightCameraFallbackInset)

        // 3. Unfolded landscape (safe.top = 0, top-right camera): compact 44 pt inline row clear of camera.
        let landscapeCamera = CGRect(x: 896, y: 12, width: 32, height: 32)
        let landscapeBar = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 951, height: 669),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [landscapeCamera],
            isLandscape: true
        )
        XCTAssertGreaterThanOrEqual(landscapeBar.contentTopPadding, CantripDuoLayoutMetrics.topBarHeight)
        XCTAssertEqual(landscapeBar.barRect.height, CantripDuoLayoutMetrics.topBarHeight)
        XCTAssertLessThan(landscapeBar.barRect.maxX, landscapeCamera.minX)

        // 4. Folded landscape (top-left camera + 59pt top-right corner): shifts minX right of camera AND maxX left of rounded corner.
        let leftCamera = CGRect(x: 0, y: 0, width: 82, height: 84)
        let foldedLandscapeBar = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 678, height: 466),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            occlusions: [leftCamera],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 84, height: 82),
                topTrailing: CGSize(width: 59, height: 59)
            ),
            isLandscape: true
        )
        XCTAssertGreaterThan(foldedLandscapeBar.barRect.minX, leftCamera.maxX)
        XCTAssertLessThan(foldedLandscapeBar.barRect.maxX, 678 - 10,
                          "Top-right buttons must clear the 59pt curved corner in folded landscape")
        XCTAssertGreaterThan(foldedLandscapeBar.spaceHeaderLeadingInset, leftCamera.maxX,
                             "Open Space Back button must clear the top-left camera in folded landscape")

        // 5. Real iOS 27.2 Duo Unfolded Landscape (951x669, TL/TT 55pt corners, right camera 84x124):
        // top-left sidebar button & status strip must clear the 55pt corner, and Space header must clear camera.
        let realLandscape = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 951, height: 669),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [CGRect(x: 867, y: 0, width: 84, height: 124)],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 55, height: 55),
                topTrailing: CGSize(width: 55, height: 55),
                bottomLeading: CGSize(width: 21, height: 21),
                bottomTrailing: CGSize(width: 21, height: 21)
            ),
            isLandscape: true
        )
        XCTAssertGreaterThanOrEqual(realLandscape.barRect.minX, 24,
                                    "Unfolded landscape top-left sidebar button must clear the 55pt rounded corner")
        XCTAssertLessThanOrEqual(realLandscape.barRect.maxX, 857,
                                 "Unfolded landscape trailing buttons must clear the 84x124 top-right camera")
        XCTAssertGreaterThanOrEqual(realLandscape.spaceStatusRect.minX, 28,
                                    "Unfolded landscape Space status strip must clear the 55pt top-left corner")
        XCTAssertGreaterThanOrEqual(realLandscape.spaceHeaderTrailingInset, 94,
                                    "Unfolded landscape Space header actions must clear the 84x124 camera extending to y=124")

        // 6. Real iOS 27.2 Duo Unfolded Upright (669x951, TL/TT 55pt corners, 144pt-wide camera at x=525..669, y=0..82):
        let realUpright = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 669, height: 951),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [CGRect(x: 525, y: 0, width: 144, height: 82)],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 55, height: 55),
                topTrailing: CGSize(width: 55, height: 55),
                bottomLeading: CGSize(width: 21, height: 21),
                bottomTrailing: CGSize(width: 21, height: 21)
            ),
            isLandscape: false
        )
        XCTAssertGreaterThanOrEqual(realUpright.barRect.minX, 24)
        XCTAssertLessThanOrEqual(realUpright.barRect.maxX, 515)
        XCTAssertGreaterThanOrEqual(realUpright.spaceHeaderTrailingInset, 154,
                                    "Unfolded upright Space header actions must clear the 144pt-wide camera")

        // 7. Real iOS 27.2 Duo Folded Portrait (466x678, safe.top=82, camera occlusion 84x174 extending past safe.top!):
        let realFoldedPortrait = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 466, height: 678),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            occlusions: [CGRect(x: 382, y: 0, width: 84, height: 174)],
            corners: CantripDuoCornerInsets(
                topLeading: .zero,
                topTrailing: CGSize(width: 84, height: 82),
                bottomLeading: .zero,
                bottomTrailing: CGSize(width: 25, height: 25)
            ),
            isLandscape: false
        )
        XCTAssertEqual(realFoldedPortrait.barRect.minX, 0, "Flat left hinge needs no corner inset")
        XCTAssertLessThanOrEqual(realFoldedPortrait.barRect.maxX, 372)
        XCTAssertGreaterThanOrEqual(realFoldedPortrait.spaceHeaderTrailingInset, 94,
                                    "Folded portrait Space header at y=82..126 must clear the tall y=0..174 camera occlusion")

        // 8. Real iOS 27.2 Duo Folded Landscape rotated with camera at bottom-right (flat hinge on top, safe.bottom=82):
        let realFoldedLandscapeBottomCam = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 678, height: 466),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 82, trailing: 0),
            occlusions: [],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 8, height: 8),
                topTrailing: CGSize(width: 8, height: 8),
                bottomLeading: .zero,
                bottomTrailing: CGSize(width: 84, height: 82)
            ),
            isLandscape: true
        )
        XCTAssertEqual(realFoldedLandscapeBottomCam.barRect.maxX, 678,
                       "When camera is confirmed at bottom-right and top is the flat hinge, top bar uses full width")
    }

    func testDrawerTopInsetReclaimsUnusedDuoSafeAreaWhileClearingCamerasAndStatusBars() {
        // 1. Real iOS 27.2 Folded Portrait LTR (466x678, safe.top=82, top-right camera x=382..466,
        //    flat left hinge topLeading=0): panel spans x=0..380, clear of camera -> compact top inset.
        let foldedPortraitLTR = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 466, height: 678),
            panelWidth: 380,
            isRightToLeft: false,
            occlusions: [CGRect(x: 382, y: 0, width: 84, height: 174)],
            corners: CantripDuoCornerInsets(
                topLeading: .zero,
                topTrailing: CGSize(width: 84, height: 82),
                bottomLeading: .zero,
                bottomTrailing: CGSize(width: 25, height: 25)
            )
        )
        XCTAssertEqual(foldedPortraitLTR, CantripDuoLayoutMetrics.drawerCompactTopInset,
                       "Folded portrait LTR drawer sits left of the top-right camera and must reclaim the empty 82pt band")

        // 2. Folded Portrait RTL (panel spans x=86..466): overlaps the top-right camera & corner -> keep safe.top.
        let foldedPortraitRTL = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 466, height: 678),
            panelWidth: 380,
            isRightToLeft: true,
            occlusions: [CGRect(x: 382, y: 0, width: 84, height: 174)],
            corners: CantripDuoCornerInsets(
                topLeading: .zero,
                topTrailing: CGSize(width: 84, height: 82)
            )
        )
        XCTAssertEqual(foldedPortraitRTL, 82,
                       "Folded portrait RTL drawer overlaps the top-right camera and must preserve safe.top")

        // 3. Folded Landscape with top-left camera (678x466, safe.top=82, camera x=0..82, topLeading=84x82): keep safe.top.
        let foldedLandscapeTopLeftCam = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 678, height: 466),
            panelWidth: 380,
            isRightToLeft: false,
            occlusions: [CGRect(x: 0, y: 0, width: 82, height: 84)],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 84, height: 82),
                topTrailing: CGSize(width: 59, height: 59)
            )
        )
        XCTAssertEqual(foldedLandscapeTopLeftCam, 82,
                       "Folded landscape with top-left camera must keep safe.top so the mascot card clears the camera")

        // 4. Folded Landscape with camera at bottom-right (safe.top=0): stays at 0.
        let foldedLandscapeBottomCam = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 0, leading: 0, bottom: 82, trailing: 0),
            screen: CGSize(width: 678, height: 466),
            panelWidth: 380,
            isRightToLeft: false,
            occlusions: [],
            corners: CantripDuoCornerInsets(
                topLeading: CGSize(width: 8, height: 8),
                topTrailing: CGSize(width: 8, height: 8),
                bottomLeading: .zero,
                bottomTrailing: CGSize(width: 84, height: 82)
            )
        )
        XCTAssertEqual(foldedLandscapeBottomCam, 0)

        // 5. Standard iPhone with visible status bar / Dynamic Island (reclaimsUnusedTopSafeArea=false): preserve safe.top.
        let standardPhone = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: false,
            safe: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 393, height: 852),
            panelWidth: 349,
            isRightToLeft: false
        )
        XCTAssertEqual(standardPhone, 59, "Standard iPhone must keep full Dynamic Island / status bar safe.top")

        // 6. Folded Landscape fallback when occlusion & corner metadata are unavailable: conservatively preserve safe.top.
        let foldedLandscapeFallback = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 678, height: 466),
            panelWidth: 380,
            isRightToLeft: false,
            occlusions: [],
            corners: .zero
        )
        XCTAssertEqual(foldedLandscapeFallback, 82,
                       "Landscape Duo without occlusion/corner metadata must conservatively preserve safe.top")

        // 7. Narrow screen where panel would enter the opposite top-right rounded corner: preserve safe.top.
        let narrowOverlap = CantripDuoLayoutMetrics.drawerTopInset(
            reclaimsUnusedTopSafeArea: true,
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            screen: CGSize(width: 420, height: 678),
            panelWidth: 376,
            isRightToLeft: false,
            occlusions: [],
            corners: CantripDuoCornerInsets(
                topLeading: .zero,
                topTrailing: CGSize(width: 84, height: 82)
            )
        )
        XCTAssertEqual(narrowOverlap, 82, "Panel reaching into topTrailing curved corner must preserve safe.top")
    }

    /// Verifies that presenting a full-screen Duo Space overlay inside `ChatNavigationView.duoShell`
    /// keeps the underlying persistent sidebar and Spaces grid widths completely frozen (zero reflow,
    /// zero 4-column -> 3-column jump, zero black right-edge gap).
    func testDuoSpaceOverlayPreservesUnderlyingGridWidthWithoutReflow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var measuredContentWidths: [CGFloat] = []

        struct Harness: View {
            @Binding var spaceOpen: Bool
            let onWidth: (CGFloat) -> Void

            var body: some View {
                ChatNavigationView(
                    isTabListPresented: .constant(false),
                    hasTabs: true,
                    canSelectTabs: true,
                    allowsSidebar: false,
                    showsPersistentSidebar: true,
                    usesDuoTopBar: true,
                    showsDuoTopBar: !spaceOpen,
                    isSpaceOverlayPresented: spaceOpen,
                    sidebar: { _, _ in EmptyView() },
                    content: {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                                if w > 0 { onWidth(w) }
                            }
                    },
                    persistentSidebar: {
                        Color.gray.frame(width: CantripDuoSidebar.width)
                    },
                    persistentRail: { EmptyView() },
                    duoTopBar: { _ in Color.clear },
                    inspector: { EmptyView() },
                    duoSpaceOverlay: { _ in
                        Color.blue.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                )
                .frame(width: 951, height: 669)
            }
        }

        let state = Box(false)
        let controller = UIHostingController(rootView: Harness(
            spaceOpen: Binding(get: { state.value }, set: { state.value = $0 }),
            onWidth: { measuredContentWidths.append($0) }
        ))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: 951, height: 669))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(350))
        let initialWidth = try XCTUnwrap(measuredContentWidths.last)
        XCTAssertGreaterThan(initialWidth, 400, "Content column must keep at least 400pt beside the sidebar")
        XCTAssertLessThanOrEqual(initialWidth, 951 - CantripDuoSidebar.width + 2,
                                 "Content column should sit beside the 288pt Duo sidebar")
        measuredContentWidths = [initialWidth]

        state.value = true
        controller.rootView = Harness(
            spaceOpen: Binding(get: { state.value }, set: { state.value = $0 }),
            onWidth: { measuredContentWidths.append($0) }
        )
        try await Task.sleep(for: .milliseconds(450))

        state.value = false
        controller.rootView = Harness(
            spaceOpen: Binding(get: { state.value }, set: { state.value = $0 }),
            onWidth: { measuredContentWidths.append($0) }
        )
        try await Task.sleep(for: .milliseconds(450))

        let minWidth = try XCTUnwrap(measuredContentWidths.min())
        let maxWidth = try XCTUnwrap(measuredContentWidths.max())
        XCTAssertEqual(minWidth, maxWidth, accuracy: 1.0,
                       "Opening and closing a Duo Space must NEVER resize the underlying content column (saw \(measuredContentWidths))")
    }

    /// Verifies that tapping the sidebar footer's server selector on iOS/Duo presents its popover
    /// UPWARD and 100% inside the window bounds (never clipping off the bottom edge).
    func testServerSelectorPopoverOpensUpwardOnScreen() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suite = "CantripServerSelectorPopoverTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var credStore: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { credStore[$0] },
            write: { credStore[$0] = $1 },
            remove: { credStore.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let home = try profiles.add(ServerDraft(
            name: "Home",
            url: "https://home.cantrip.example",
            credential: "tok-home",
            tailscaleOnly: true
        ))
        _ = try profiles.add(ServerDraft(
            name: "Studio",
            url: "https://studio.cantrip.example",
            credential: "tok-studio",
            tailscaleOnly: true
        ))
        try profiles.select(home)
        let remote = CantripRemoteModel(servers: profiles)
        defer { defaults.removePersistentDomain(forName: suite) }

        let view = VStack(spacing: 0) {
            Spacer()
            CantripServerSelectorFooter(
                remote: remote,
                isLocalActive: false,
                onSelectLocal: {},
                onManageHosts: {},
                initialPopoverOpen: true
            )
            .frame(width: CantripDuoSidebar.width)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(CantripHomeTheme.sidebarBackground)
        .preferredColorScheme(.dark)

        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = .dark
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            controller.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(650))
        controller.view.layoutIfNeeded()

        let presented = try XCTUnwrap(controller.presentedViewController, "Server selector popover must present")
        let popFrame = presented.view.convert(presented.view.bounds, to: window)
        XCTAssertGreaterThanOrEqual(popFrame.minY, 0, "Server selector popover must not clip off top (frame=\(popFrame))")
        XCTAssertLessThanOrEqual(popFrame.maxY, window.bounds.height,
                                 "Server selector popover must open upward inside screen, not off bottom (frame=\(popFrame), win=\(window.bounds))")
        XCTAssertGreaterThan(popFrame.height, 150, "Server selector popover must have full usable height (frame=\(popFrame))")
        XCTAssertGreaterThanOrEqual(popFrame.minX, 0, "Server selector popover must not clip off left (frame=\(popFrame))")
        XCTAssertLessThanOrEqual(popFrame.maxX, window.bounds.width, "Server selector popover must not clip off right (frame=\(popFrame))")

        if let outPath = ProcessInfo.processInfo.environment["SERVER_POPOVER_SHOT_PATH"], !outPath.isEmpty {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: outPath))
        }
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    /// The iPhone Duo open upright (669 x 951 pt, an 81 pt status band): the app-drawn rail, always open
    /// with only its actions, in Home and in a tab (dark, as the app always is), and at a large text size.
    /// Set TEST_RUNNER_HOME_TABS_ARTIFACT_DIR.
    func testUprightRailScreenshots() async throws {
        let directory = ProcessInfo.processInfo.environment["TEST_RUNNER_HOME_TABS_ARTIFACT_DIR"]
        guard let directory, !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_HOME_TABS_ARTIFACT_DIR to render the upright Duo rail.")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let band: CGFloat = 81

        func items(home: Bool) -> CantripDuoBarItems {
            CantripDuoBarItems(
                leading: AnyView(CantripDuoSidebarToggle(isOpen: false, workingCount: 2) {}),
                settings: AnyView(ChatSettingsButton {}),
                mac: AnyView(CantripViewMacButton {}),
                menu: AnyView(ChatMenuIcon(systemName: home ? "line.3.horizontal" : "ellipsis"))
            )
        }
        func screen(home: Bool) -> some View {
            HStack(spacing: 0) {
                VStack(alignment: .trailing, spacing: 12) {
                    Text("When does the second stage open?")
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.accentColor, in: Capsule()).foregroundStyle(.white)
                    Text("Friday at 4 PM, beside the main pier.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                    Text("Message…")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))
                CantripDuoAppRail(dividerTop: band, items: items(home: home))
            }
        }
        let cases: [(String, Bool, UIUserInterfaceStyle, DynamicTypeSize)] = [
            ("home-dark", true, .dark, .large),
            ("tab-dark", false, .dark, .large),
            ("home-dark-ax3", true, .dark, .accessibility3),
        ]
        for (name, home, style, size) in cases {
            let controller = UIHostingController(rootView: screen(home: home).dynamicTypeSize(size))
            controller.overrideUserInterfaceStyle = style
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: CGSize(width: 669, height: 951))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            let extra = controller.view.safeAreaInsets
            controller.additionalSafeAreaInsets = UIEdgeInsets(top: band - extra.top + controller.additionalSafeAreaInsets.top,
                                                               left: -extra.left, bottom: -extra.bottom, right: -extra.right)
            try await Task.sleep(for: .milliseconds(500))
            controller.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: output.appendingPathComponent("duo-bar-upright-\(name).png"))
        }
    }
}
