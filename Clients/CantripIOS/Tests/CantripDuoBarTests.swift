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

        // 4. Folded landscape (top-left camera): shifts bar minX right of the left camera cutout.
        let leftCamera = CGRect(x: 0, y: 0, width: 82, height: 84)
        let foldedLandscapeBar = CantripDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 678, height: 466),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            occlusions: [leftCamera],
            isLandscape: true
        )
        XCTAssertGreaterThan(foldedLandscapeBar.barRect.minX, leftCamera.maxX)
        XCTAssertEqual(foldedLandscapeBar.barRect.maxX, 678)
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
