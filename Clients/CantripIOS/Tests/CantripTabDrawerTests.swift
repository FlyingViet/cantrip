import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class CantripTabDrawerTests: XCTestCase {
    func testASidewaysRightSwipeFromAnywhereOpensTheDrawer() {
        CantripSwipeZones.exemptFrames = []
        for x: CGFloat in [0, 24, 160, 350] {
            XCTAssertTrue(CantripDrawerGesture.shouldOpen(
                start: CGPoint(x: x, y: 300), translation: CGSize(width: 80, height: 10)
            ), "A swipe right opens it wherever it starts (x \(x))")
        }
        for translation in [
            CGSize(width: 20, height: 0),
            CGSize(width: -100, height: 0),
            CGSize(width: 60, height: 120),
            CGSize(width: 60, height: -120),
            CGSize(width: 60, height: 40)
        ] {
            XCTAssertFalse(CantripDrawerGesture.shouldOpen(start: .zero, translation: translation),
                           "Short, leftward or not mostly sideways: \(translation)")
        }
        // A map or sideways scroller keeps swipes that start on it.
        CantripSwipeZones.exemptFrames = [CGRect(x: 0, y: 200, width: 390, height: 180)]
        defer { CantripSwipeZones.exemptFrames = [] }
        XCTAssertFalse(CantripDrawerGesture.shouldOpen(start: CGPoint(x: 120, y: 250), translation: CGSize(width: 120, height: 0)))
        XCTAssertTrue(CantripDrawerGesture.shouldOpen(start: CGPoint(x: 120, y: 500), translation: CGSize(width: 120, height: 0)))
    }

    func testASwipeNeverCountsAsATapOnWhatItStartedOn() {
        XCTAssertTrue(CantripSwipeTaps.allowsTap())
        // Within the slop it's still a tap; up or down is a scroll, which cancels taps itself.
        CantripSwipeTaps.moved(CGSize(width: 8, height: 2))
        CantripSwipeTaps.moved(CGSize(width: 12, height: 40))
        XCTAssertTrue(CantripSwipeTaps.allowsTap())
        CantripSwipeTaps.ended()
        XCTAssertTrue(CantripSwipeTaps.allowsTap(), "A drag that was never a swipe leaves taps alone")

        // Past the slop, more across than up or down: a swipe, until just after it lifts.
        CantripSwipeTaps.moved(CGSize(width: 12, height: 5))
        XCTAssertFalse(CantripSwipeTaps.allowsTap())
        var opened: [String] = []
        let open = CantripSwipeTaps.tap { (id: String) in opened.append(id) }
        open("during")
        let lift = Date()
        CantripSwipeTaps.ended(at: lift)
        XCTAssertFalse(CantripSwipeTaps.allowsTap(at: lift.addingTimeInterval(0.2)), "The lift that ends it isn't a tap")
        XCTAssertTrue(CantripSwipeTaps.allowsTap(at: lift.addingTimeInterval(CantripSwipeTaps.settle + 0.05)))

        // Leftward swipes count too (they put the drawer away).
        CantripSwipeTaps.moved(CGSize(width: -30, height: 4))
        XCTAssertFalse(CantripSwipeTaps.allowsTap())
        CantripSwipeTaps.ended(at: .distantPast)
        open("tap")
        XCTAssertEqual(opened, ["tap"], "Only the plain tap opens")
    }

    func testClosingRequiresLeftSwipeNotVerticalTabScrolling() {
        XCTAssertTrue(CantripDrawerGesture.shouldClose(translation: CGSize(width: -80, height: 10)))
        for translation in [
            CGSize(width: 80, height: 0),
            CGSize(width: -20, height: 0),
            CGSize(width: -60, height: 120),
            CGSize(width: -60, height: -120)
        ] {
            XCTAssertFalse(CantripDrawerGesture.shouldClose(translation: translation))
        }
    }

    func testDrawerAlwaysLeavesATappableDismissAreaAndCapsTabletWidth() {
        for width: CGFloat in [288, 320, 393, 720, 1024] {
            let panelWidth = CantripDrawerGesture.panelWidth(available: width)
            XCTAssertLessThanOrEqual(panelWidth, 380)
            XCTAssertGreaterThanOrEqual(width - panelWidth, 44)
            XCTAssertGreaterThan(panelWidth, 200)
        }
    }

    private func sessions() -> [CantripRemoteSession] {
        (0..<40).map { index in
            CantripRemoteSession(
                id: "tab-\(index)", title: String(repeating: "Project ", count: 6),
                workdir: "/tmp", isStreaming: index.isMultiple(of: 2),
                canResume: false, councilMode: false, queuedCount: index,
                status: nil, messages: nil, supportsImageAttachments: nil, queued: nil,
                isLocked: index.isMultiple(of: 3), supportsTabReordering: true
            )
        }
    }

    func testListTracksIDsAcrossDuplicateTitlesReorderingAndRemoval() {
        let tabs = sessions()
        var selectedIDs: [String] = []
        let list = CantripTabList(
            sessions: Array(tabs.reversed()), selectedSessionID: tabs[12].id,
            onSelect: { selectedIDs.append($0) }, actions: { _ in EmptyView() }
        )
        XCTAssertEqual(list.selectedSession, tabs[12])
        list.onSelect(tabs[0].id)
        list.onSelect(tabs[12].id)
        XCTAssertEqual(selectedIDs, [tabs[0].id, tabs[12].id])
        let removed = CantripTabList(
            sessions: Array(tabs.dropFirst()), selectedSessionID: tabs[0].id,
            onSelect: { _ in XCTFail("Removal must not switch tabs") }, actions: { _ in EmptyView() }
        )
        XCTAssertNil(removed.selectedSession)
    }

    func testManyTabsScrollAtNarrowAndTabletWidthsWithLargeText() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        for width: CGFloat in [244, 349, 380] {
            for size: DynamicTypeSize in [.large, .accessibility5] {
                let list = CantripTabList(
                    sessions: sessions(), selectedSessionID: "tab-0",
                    onSelect: { _ in }, onMove: { _, _, _ in },
                    actions: { _ in Button("Rename Tab") {} }
                )
                .environment(\.dynamicTypeSize, size)
                let controller = UIHostingController(rootView: list)
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: width, height: 600)
                window.rootViewController = controller
                window.makeKeyAndVisible()
                defer { window.isHidden = true }
                controller.view.layoutIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                let scroll = try XCTUnwrap(scrollView(in: controller.view))
                XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
                XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1)
            }
        }
    }

    func testDrawerRendersAgeOnOrdinaryRowsAndLaneColoredStackedBadgeWithoutOverflow() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let fiveMinutesAgo = Date().timeIntervalSince1970 - 300

        func render(_ tabs: [CantripRemoteSession], width: CGFloat, size: DynamicTypeSize) throws -> (UIImage, UIScrollView) {
            let list = CantripTabList(
                sessions: tabs, selectedSessionID: nil,
                onSelect: { _ in }, actions: { _ in EmptyView() }
            )
            .environment(\.dynamicTypeSize, size)
            .environment(\.colorScheme, .light)
            .background(Color.white)
            let controller = UIHostingController(rootView: list)
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = .light
            window.frame = CGRect(x: 0, y: 0, width: width, height: 280)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            controller.view.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            let scroll = try XCTUnwrap(scrollView(in: controller.view))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            return (image, scroll)
        }

        func rgbaBytes(_ image: UIImage) throws -> (Data, Int, Int) {
            let cg = try XCTUnwrap(image.cgImage)
            let width = cg.width, height = cg.height
            var bytes = Data(count: width * height * 4)
            bytes.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(
                        data: base, width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else { return }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            return (bytes, width, height)
        }

        // Ordinary row must render its trailing age timestamp (was hidden when age moved inside `if let stacked`).
        let plainWithoutAge = CantripRemoteSession(
            id: "ordinary", title: "Cantrip", workdir: "/tmp", isStreaming: false,
            canResume: false, councilMode: false, queuedCount: 0, status: nil,
            messages: nil, supportsImageAttachments: nil, queued: nil
        )
        var plainWithAge = plainWithoutAge
        plainWithAge.lastActivityAt = fiveMinutesAgo

        let (imgNoAge, _) = try render([plainWithoutAge], width: 320, size: .large)
        let (imgWithAge, _) = try render([plainWithAge], width: 320, size: .large)
        let (bytesNoAge, w, h) = try rgbaBytes(imgNoAge)
        let (bytesWithAge, _, _) = try rgbaBytes(imgWithAge)
        var trailingDiffPixels = 0
        for y in 0..<min(h, 90) {
            for x in (w * 2 / 3)..<w {
                let i = (y * w + x) * 4
                if abs(Int(bytesNoAge[i]) - Int(bytesWithAge[i])) > 8
                    || abs(Int(bytesNoAge[i + 1]) - Int(bytesWithAge[i + 1])) > 8
                    || abs(Int(bytesNoAge[i + 2]) - Int(bytesWithAge[i + 2])) > 8 {
                    trailingDiffPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(trailingDiffPixels, 10, "Ordinary drawer row must render its trailing CantripTabAgeText timestamp")

        // Stacked child row must render its lane-colored "stacked on <X>" badge (not overridden to .primary)
        // and lay out cleanly alongside ordinary rows across iPhone/Duo widths and accessibility text sizes.
        var stackedChild = CantripRemoteSession(
            id: "stacked", title: "Beta consumer with a longer title", workdir: "/tmp", isStreaming: false,
            canResume: false, councilMode: false, queuedCount: 0, status: nil,
            messages: nil, supportsImageAttachments: nil, queued: nil
        )
        stackedChild.lastActivityAt = fiveMinutesAgo
        stackedChild.parentID = "ordinary"
        stackedChild.child = CantripRemoteChildTab(
            state: .working, title: "Beta consumer", parentTitle: "Cantrip", statusLine: "Working",
            branch: "cantrip/child/beta", baseBranch: "main", repoName: "Cantrip",
            stackedOnID: "alpha", stackedOnTitle: "Alpha parser", stackedOnBranch: "cantrip/child/alpha"
        )
        var unstackedChild = stackedChild
        unstackedChild.child?.stackedOnTitle = nil

        let (imgUnstacked, _) = try render([unstackedChild], width: 320, size: .large)
        let (imgStacked, _) = try render([stackedChild], width: 320, size: .large)
        let (bytesUnstacked, sw, sh) = try rgbaBytes(imgUnstacked)
        let (bytesStacked, _, _) = try rgbaBytes(imgStacked)
        var addedTealPixels = 0
        for y in 0..<min(sh, 140) {
            for x in 0..<sw {
                let i = (y * sw + x) * 4
                let r = Int(bytesStacked[i]), g = Int(bytesStacked[i + 1]), b = Int(bytesStacked[i + 2])
                let wasTeal = (Int(bytesUnstacked[i + 2]) - Int(bytesUnstacked[i]) > 35)
                    && (Int(bytesUnstacked[i + 1]) - Int(bytesUnstacked[i]) > 25)
                let isTeal = (b - r > 35) && (g - r > 25)
                if isTeal && !wasTeal {
                    addedTealPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(addedTealPixels, 20, "Stacked badge must keep CantripChildTabStyle.lane color instead of .primary")

        for width: CGFloat in [320, 393, 466] {
            for size: DynamicTypeSize in [.large, .accessibility3] {
                let (_, scroll) = try render([plainWithAge, stackedChild], width: width, size: size)
                XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1, "Drawer rows must not overflow horizontally at \(width)pt / \(size)")
            }
        }
    }

    func testHoldToDragDropsUseStableIDsInBothDirectionsWithoutSelecting() {
        let tabs = sessions()
        var moves: [(String, String, Bool)] = []
        let list = CantripTabList(
            sessions: tabs, selectedSessionID: tabs[12].id,
            onSelect: { _ in XCTFail("Reordering must not select or dismiss the drawer") },
            onMove: { moves.append(($0, $1, $2)) }, actions: { _ in EmptyView() }
        )
        func drop(_ id: String, on target: Int) -> Bool {
            list.drop(CantripTabDrag.payload(tab: id), onTab: tabs[target])
        }
        XCTAssertTrue(drop("tab-0", on: 39))
        XCTAssertEqual(moves.last?.0, "tab-0")
        XCTAssertEqual(moves.last?.1, "tab-39")
        XCTAssertEqual(moves.last?.2, true, "Moving down lands after the target")
        XCTAssertTrue(drop("tab-39", on: 0))
        XCTAssertEqual(moves.last?.2, false, "Moving up lands before the target")
        XCTAssertTrue(drop("tab-12", on: 13))
        XCTAssertEqual(moves.last?.0, "tab-12")
        XCTAssertEqual(moves.last?.1, "tab-13")
        XCTAssertEqual(moves.last?.2, true)
        XCTAssertTrue(drop("tab-12", on: 11))
        XCTAssertEqual(moves.last?.1, "tab-11")
        XCTAssertEqual(moves.last?.2, false)
        XCTAssertFalse(drop("tab-0", on: 0), "Dropping a tab on itself does nothing")
        XCTAssertFalse(list.drop("not a tab", onTab: tabs[3]))
        XCTAssertEqual(moves.count, 4)
        XCTAssertEqual(list.selectedSession?.id, tabs[12].id)

        var legacy = tabs
        legacy[0].supportsTabReordering = nil
        let oldHost = CantripTabList(
            sessions: legacy, selectedSessionID: nil, onSelect: { _ in },
            onMove: { _, _, _ in XCTFail("Old hosts must not offer reordering") },
            actions: { _ in EmptyView() }
        )
        XCTAssertFalse(oldHost.drop(CantripTabDrag.payload(tab: "tab-0"), onTab: legacy[2]))
        XCTAssertFalse(oldHost.drop(CantripTabDrag.payload(tab: "tab-1"), onTab: legacy[0]))
        let filtered = CantripTabList(
            sessions: tabs, selectedSessionID: nil, onSelect: { _ in }, actions: { _ in EmptyView() }
        )
        XCTAssertFalse(filtered.drop(CantripTabDrag.payload(tab: "tab-0"), onTab: tabs[3]),
                       "Without onMove (a filtered list) drops do nothing")
    }

    func testRowsHaveNoHandlesAndCanBeDraggedAfterAHold() async throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let state = ReorderingListState(tabs: Array(sessions().prefix(3)))
        let controller = UIHostingController(rootView: ReorderingListHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 349, height: 700)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(300))
        controller.view.layoutIfNeeded()
        // A scroll view, not an editable List: no ≡ reorder handles. Touch-and-hold drags and the
        // still-hold menu are covered by CantripTabSectionsUITests.
        XCTAssertNotNil(scrollView(in: controller.view))
        let views = allViews(in: controller.view)
        XCTAssertFalse(views.contains { ($0 as? UICollectionView)?.isEditing == true || ($0 as? UITableView)?.isEditing == true },
                       "No list is in edit mode")
        let reorderViews = views.map { String(describing: type(of: $0)) }.filter { $0.contains("ReorderControl") || $0.contains("ReorderAccessory") }
        XCTAssertTrue(reorderViews.isEmpty, "No reorder control is drawn: \(reorderViews)")
        XCTAssertFalse(views.flatMap(\.interactions).filter { $0 is UIDragInteraction }.isEmpty,
                       "Tabs can be dragged after touch and hold")
    }

    private func allViews(in view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }

    func testOverlayKeepsChatMountedAndClosesWhenSwitchingIsDisabled() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let state = DrawerState()
        let controller = UIHostingController(rootView: DrawerHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        XCTAssertEqual(state.contentAppearances, 1)

        state.isPresented = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        let frame = try XCTUnwrap(state.panelFrame)
        let safeFrame = controller.view.safeAreaLayoutGuide.layoutFrame
        XCTAssertEqual(frame.minX, safeFrame.minX, accuracy: 1)
        XCTAssertEqual(frame.width, CantripDrawerGesture.panelWidth(available: safeFrame.width), accuracy: 1)
        XCTAssertEqual(state.contentAppearances, 1, "Opening tabs must not rebuild the chat or composer")

        state.isEnabled = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertFalse(state.isPresented)
        XCTAssertEqual(state.contentAppearances, 1)
    }

    func testDrawerReclaimsUnusedTopSafeAreaWhenRequestedAndPreservesStandardSafeArea() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )

        func measurePanelMinY(reclaimsTop: Bool) throws -> (panelMinY: CGFloat, safeMinY: CGFloat) {
            let state = DrawerState()
            state.isPresented = true
            let controller = UIHostingController(
                rootView: DrawerHarness(state: state, reclaimsUnusedTopSafeArea: reclaimsTop)
            )
            // Simulate a folded portrait Duo outer display (466x678) whose 82pt top safe area
            // comes from the top-right camera while the system status bar is hidden.
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 466, height: 678)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let baseTop = window.safeAreaInsets.top
            controller.additionalSafeAreaInsets = UIEdgeInsets(
                top: max(0, 82 - baseTop),
                left: 0,
                bottom: 0,
                right: 0
            )
            controller.view.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            let frame = try XCTUnwrap(state.panelFrame)
            let safeMinY = controller.view.safeAreaLayoutGuide.layoutFrame.minY
            return (frame.minY, safeMinY)
        }

        let standard = try measurePanelMinY(reclaimsTop: false)
        XCTAssertGreaterThanOrEqual(standard.safeMinY, 80, "Test fixture must provide an ~82pt top safe area")
        XCTAssertEqual(
            standard.panelMinY, standard.safeMinY, accuracy: 2,
            "Standard drawer (visible status bar / Dynamic Island) must start below safe.top"
        )

        let reclaimed = try measurePanelMinY(reclaimsTop: true)
        XCTAssertEqual(
            reclaimed.panelMinY, CantripDuoLayoutMetrics.drawerCompactTopInset, accuracy: 2,
            "Duo drawer with hidden status bar must reclaim the empty 82pt top band instead of leaving blank space"
        )
    }

    func testInteractiveDrawerTrackingMathAndSettleThresholds() {
        // Horizontal dominance required for both opening and closing.
        XCTAssertTrue(CantripDrawerGesture.shouldBeginTracking(
            isOpen: false, signedTranslationX: 16, translationY: 4, signedVelocityX: 180, velocityY: 20
        ))
        XCTAssertFalse(CantripDrawerGesture.shouldBeginTracking(
            isOpen: false, signedTranslationX: -20, translationY: 2, signedVelocityX: -200, velocityY: 0
        ), "Leftward drag when closed must not open drawer")
        XCTAssertFalse(CantripDrawerGesture.shouldBeginTracking(
            isOpen: false, signedTranslationX: 14, translationY: 22, signedVelocityX: 60, velocityY: 260
        ), "Vertical scrolling must not open drawer")
        XCTAssertTrue(CantripDrawerGesture.shouldBeginTracking(
            isOpen: true, signedTranslationX: -18, translationY: 3, signedVelocityX: -220, velocityY: 10
        ))
        XCTAssertFalse(CantripDrawerGesture.shouldBeginTracking(
            isOpen: true, signedTranslationX: 24, translationY: 0, signedVelocityX: 250, velocityY: 0
        ), "Rightward drag when already open must not start close")

        // Progress clamps cleanly to [0, 1].
        XCTAssertEqual(CantripDrawerGesture.progress(startProgress: 0, signedTranslationX: 144, panelWidth: 288), 0.5, accuracy: 0.001)
        XCTAssertEqual(CantripDrawerGesture.progress(startProgress: 0, signedTranslationX: 500, panelWidth: 288), 1.0, accuracy: 0.001)
        XCTAssertEqual(CantripDrawerGesture.progress(startProgress: 1, signedTranslationX: -144, panelWidth: 288), 0.5, accuracy: 0.001)
        XCTAssertEqual(CantripDrawerGesture.progress(startProgress: 1, signedTranslationX: -500, panelWidth: 288), 0.0, accuracy: 0.001)

        // Open settle: short slow pull cancels; slow drag past 35% opens; quick short flick opens.
        XCTAssertFalse(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: false, progress: 0.18, signedTranslationX: 60, signedVelocityX: 0, panelWidth: 349
        ), "Short slow right pull must spring back closed")
        XCTAssertTrue(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: false, progress: 0.38, signedTranslationX: 133, signedVelocityX: 0, panelWidth: 349
        ), "Slow right drag past 35% must finish opening")
        XCTAssertTrue(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: false, progress: 0.25, signedTranslationX: 90, signedVelocityX: 1200, panelWidth: 349
        ), "Fast short right flick must finish opening")

        // Close settle: short slow pull stays open; slow drag past 35% closes; quick left flick closes.
        XCTAssertTrue(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: true, progress: 0.82, signedTranslationX: -60, signedVelocityX: 0, panelWidth: 349
        ), "Short slow left pull must spring back open")
        XCTAssertFalse(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: true, progress: 0.60, signedTranslationX: -140, signedVelocityX: 0, panelWidth: 349
        ), "Slow left drag past 35% closed must finish closing")
        XCTAssertFalse(CantripDrawerGesture.shouldSettleOpen(
            startedOpen: true, progress: 0.85, signedTranslationX: -50, signedVelocityX: -900, panelWidth: 349
        ), "Fast short left flick must finish closing")

        // Settle duration is bounded and shorter for faster flicks.
        let slowDuration = CantripDrawerGesture.settleDuration(from: 0.4, to: 1, signedVelocityX: 100, panelWidth: 349)
        let fastDuration = CantripDrawerGesture.settleDuration(from: 0.4, to: 1, signedVelocityX: 2000, panelWidth: 349)
        XCTAssertGreaterThanOrEqual(fastDuration, CantripDrawerGesture.minimumSettleDuration)
        XCTAssertLessThanOrEqual(slowDuration, CantripDrawerGesture.defaultSettleDuration)
        XCTAssertLessThanOrEqual(fastDuration, slowDuration)
    }

    func testInteractiveDrawerPanRecognizerCooperatesWithScrollViewsAndLongPress() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let state = DrawerState()
        let controller = UIHostingController(rootView: DrawerHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

        let pan = try XCTUnwrap(
            (window.gestureRecognizers ?? []).compactMap { $0 as? CantripDrawerPanRecognizer }.first,
            "CantripTabDrawer must install a CantripDrawerPanRecognizer on the window"
        )
        XCTAssertTrue(pan.isEnabled)
        XCTAssertTrue(pan.cancelsTouchesInView, "Must cancel taps/links underneath once horizontal swipe begins")
        XCTAssertFalse(pan.delaysTouchesBegan, "Must never delay normal taps or vertical scrolling")

        let delegate = try XCTUnwrap(pan.delegate)
        let verticalScroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 600))
        verticalScroll.contentSize = CGSize(width: 393, height: 1400)
        XCTAssertTrue(
            delegate.gestureRecognizer?(pan, shouldBeRequiredToFailBy: verticalScroll.panGestureRecognizer) ?? false,
            "Vertical-only scroll views must yield to confirmed horizontal menu swipes"
        )

        let horizontalScroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 393, height: 180))
        horizontalScroll.contentSize = CGSize(width: 900, height: 180)
        XCTAssertFalse(
            delegate.gestureRecognizer?(pan, shouldBeRequiredToFailBy: horizontalScroll.panGestureRecognizer) ?? true,
            "Horizontal scroll views must NOT be blocked by the drawer pan recognizer"
        )

        let longPress = UILongPressGestureRecognizer()
        XCTAssertFalse(
            delegate.gestureRecognizer?(pan, shouldBeRequiredToFailBy: longPress) ?? true,
            "Long-press context menus and tab drag-to-reorder must NOT wait on the drawer pan recognizer"
        )

        state.isEnabled = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertFalse(pan.isEnabled, "Disabling the drawer must disable its pan recognizer")
    }

    func testNormalizedSpringVelocityMatchesFingerDirectionAndClamps() {
        // Opening flick toward target: positive normalized velocity.
        let openVel = CantripDrawerGesture.normalizedSpringVelocity(
            from: 0.2, to: 1.0, signedVelocityX: 1152, panelWidth: 288
        )
        XCTAssertEqual(openVel, 5.0, accuracy: 0.001)

        // Closing flick toward target (both remaining and velocity negative): positive normalized velocity.
        let closeVel = CantripDrawerGesture.normalizedSpringVelocity(
            from: 0.8, to: 0.0, signedVelocityX: -1152, panelWidth: 288
        )
        XCTAssertEqual(closeVel, 5.0, accuracy: 0.001)

        // Short open drag released while still drifting slightly right -> reverses smoothly back to 0.
        let cancelVel = CantripDrawerGesture.normalizedSpringVelocity(
            from: 0.2, to: 0.0, signedVelocityX: 115.2, panelWidth: 288
        )
        XCTAssertEqual(cancelVel, -2.0, accuracy: 0.001)

        // Tiny remaining distance avoids division blow-up.
        XCTAssertEqual(
            CantripDrawerGesture.normalizedSpringVelocity(from: 0.995, to: 1.0, signedVelocityX: 2000, panelWidth: 288),
            0
        )

        // Extreme flick clamps cleanly to maximumNormalizedSpringVelocity.
        XCTAssertEqual(
            CantripDrawerGesture.normalizedSpringVelocity(from: 0.5, to: 1.0, signedVelocityX: 50_000, panelWidth: 288),
            CantripDrawerGesture.maximumNormalizedSpringVelocity
        )
    }

    func testConversationReadingLayoutStaysStableAcrossDuoSidebarWidths() {
        let closed = ConversationReadingLayout(width: 951)
        let open = ConversationReadingLayout(width: 645)
        XCTAssertEqual(closed, open, "Unfolded Duo side-by-side sidebar drag must not invalidate ChatView layout state")
        XCTAssertTrue(closed.usesWideReadingColumn)
        XCTAssertFalse(closed.isCompactWidth)
        XCTAssertEqual(closed.horizontalMargin, 20)

        let compactPhone = ConversationReadingLayout(width: 360)
        XCTAssertFalse(compactPhone.usesWideReadingColumn)
        XCTAssertTrue(compactPhone.isCompactWidth)
        XCTAssertEqual(compactPhone.horizontalMargin, 0)

        let wideIPad = ConversationReadingLayout(width: 1200)
        XCTAssertTrue(wideIPad.usesWideReadingColumn)
        XCTAssertEqual(wideIPad.horizontalMargin, 90)
    }

    func testDrawerMotionIsolatesPerFrameDragFromPanelRebuildsAndDefersCommit() throws {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let motion = CantripDrawerMotion(isOpen: false)
        let counts = MotionRebuildCounter()
        let controller = UIHostingController(rootView: IsolatedMotionHarness(motion: motion, counts: counts))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        motion.beginDrag(currentlyOpen: false, signedTranslationX: 16, panelWidth: 288, freezesTranscriptWidth: true)
        XCTAssertTrue(motion.isMounted)
        XCTAssertTrue(motion.isInteracting)
        XCTAssertTrue(motion.widthFreeze.isFrozen, "Side-by-side drag must freeze transcript width before progress moves")
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let shellAfterMount = counts.shellBodyCount
        let panelAfterMount = counts.panelBodyCount
        for step in 1...25 {
            motion.updateDrag(signedTranslationX: CGFloat(16 + step * 10), panelWidth: 288)
            controller.view.layoutIfNeeded()
        }
        XCTAssertEqual(counts.shellBodyCount, shellAfterMount, "120Hz drag frames must never re-evaluate the outer shell body")
        XCTAssertEqual(counts.panelBodyCount, panelAfterMount, "120Hz drag frames must never re-evaluate the sidebar panel body")

        var committed: [Bool] = []
        motion.endDrag(
            startedOpen: false,
            signedTranslationX: 266,
            signedVelocityX: 900,
            panelWidth: 288,
            reduceMotion: true
        ) { committed.append($0) }
        XCTAssertEqual(committed, [true])
        XCTAssertFalse(motion.isInteracting)
        XCTAssertFalse(motion.widthFreeze.isFrozen, "Transcript width must unfreeze once settle completes")
        XCTAssertTrue(motion.isMounted)
        XCTAssertEqual(motion.progress, 1.0, accuracy: 0.001)

        // Rapid double-tap programmatic toggle mid-flight must retarget cleanly and never leave sidebar stuck.
        motion.animateProgrammatic(toOpen: false, reduceMotion: false, freezesTranscriptWidth: true)
        XCTAssertTrue(motion.isSettling)
        motion.animateProgrammatic(toOpen: true, reduceMotion: true, freezesTranscriptWidth: true)
        XCTAssertTrue(motion.isMounted)
        XCTAssertFalse(motion.isSettling)
        XCTAssertFalse(motion.widthFreeze.isFrozen)
        XCTAssertEqual(motion.progress, 1.0, accuracy: 0.001)
    }

    func testFrozenWidthTranscriptLayoutPreventsPerFrameTextKitRelayoutDuringDrag() throws {
        // Pure visible-band selection checks (only rows intersecting viewport + buffer reflow live).
        let origins = (0..<30).map { CGFloat($0) * 120 }
        let sizes = Array(repeating: CGSize(width: 631, height: 106), count: 30)
        let bottomIndices = CantripAdaptiveTranscriptState.visibleRowIndices(
            originsY: origins, sizes: sizes, visibleRect: CGRect(x: 0, y: 2950, width: 663, height: 650)
        )
        XCTAssertTrue(bottomIndices.contains(29), "Bottom-most visible row must reflow live")
        XCTAssertFalse(bottomIndices.contains(0), "Far off-screen row 0 must stay cached during slide")
        XCTAssertLessThanOrEqual(bottomIndices.count, 10, "Only visible viewport + safety buffer rows should reflow")

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        // Start with sidebar OPEN (width 288 -> chat width 663 -> inner row width 631) so swiping
        // closed tests expanding visible text fluidly from 631 -> 775 -> 919 with zero right void.
        let motion = CantripDrawerMotion(isOpen: true)
        let widthTracker = RowWidthTracker()
        let paragraphs = (0..<30).map { index in
            "Turn \(index): Long assistant markdown reply describing architecture trade-offs, TextKit 2 measurement caches, CoreAnimation GPU transforms, and unfolded iPhone Duo side-by-side layout smoothness across 120Hz ProMotion frames."
        }
        let controller = UIHostingController(
            rootView: FrozenTranscriptDragHarness(motion: motion, paragraphs: paragraphs, tracker: widthTracker)
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        let settledOpenWidth = widthTracker.lastRowWidth
        XCTAssertGreaterThan(settledOpenWidth, 450, "Settled open-sidebar row width must populate")
        XCTAssertEqual(widthTracker.firstRowWidth, settledOpenWidth, accuracy: 2)

        motion.beginDrag(currentlyOpen: true, signedTranslationX: -12, panelWidth: 288, freezesTranscriptWidth: true)
        controller.view.layoutIfNeeded()

        // Mid-slide at progress = 0.5 (sidebar retracts 144pt -> chat gains exactly 144pt):
        // the visible row MUST fluidly expand by +144pt (zero empty void on the right!),
        // while the off-screen top row stays frozen at `settledOpenWidth`.
        motion.updateDrag(signedTranslationX: -144, panelWidth: 288)
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(
            widthTracker.lastRowWidth, settledOpenWidth + 144, accuracy: 3,
            "Visible transcript row must fluidly adjust its width mid-slide (got \(widthTracker.lastRowWidth)pt, expected \(settledOpenWidth + 144)pt)"
        )
        XCTAssertEqual(
            widthTracker.firstRowWidth, settledOpenWidth, accuracy: 3,
            "Off-screen top row must stay frozen at its cached settled width during the slide"
        )

        // 25 continuous drag frames across all 30 TextKit turns.
        for step in 1...25 {
            motion.updateDrag(signedTranslationX: -CGFloat(12 + step * 11), panelWidth: 288)
            controller.view.layoutIfNeeded()
        }
        let scroll = try XCTUnwrap(scrollView(in: controller.view))
        XCTAssertLessThanOrEqual(
            scroll.contentSize.width,
            scroll.bounds.width + 1,
            "Adaptive transcript layout must report viewport width so horizontal scrolling never activates"
        )

        motion.reset(toOpen: false)
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertFalse(motion.widthFreeze.isFrozen)
        XCTAssertEqual(widthTracker.firstRowWidth, settledOpenWidth + 288, accuracy: 3, "Off-screen row must unlock to full width after settle")
        XCTAssertEqual(widthTracker.lastRowWidth, settledOpenWidth + 288, accuracy: 3, "Visible row remains at full width with zero snap")
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }
}

@MainActor
private final class ReorderingListState: ObservableObject {
    @Published var tabs: [CantripRemoteSession]
    var moves = 0

    init(tabs: [CantripRemoteSession]) { self.tabs = tabs }
}

private struct ReorderingListHarness: View {
    @ObservedObject var state: ReorderingListState

    var body: some View {
        CantripTabList(
            sessions: state.tabs, selectedSessionID: "tab-0",
            onSelect: { _ in XCTFail("Dragging must not select or dismiss") },
            onMove: { id, targetID, after in
                var tabs = state.tabs
                let moved = tabs.remove(at: tabs.firstIndex { $0.id == id }!)
                let target = tabs.firstIndex { $0.id == targetID }!
                tabs.insert(moved, at: target + (after ? 1 : 0))
                state.tabs = tabs
                state.moves += 1
            },
            actions: { _ in EmptyView() }
        )
    }
}

@MainActor
private final class DrawerState: ObservableObject {
    @Published var isPresented = false
    @Published var isEnabled = true
    var panelFrame: CGRect?
    var contentAppearances = 0
}

private struct DrawerHarness: View {
    @ObservedObject var state: DrawerState
    var reclaimsUnusedTopSafeArea = false

    var body: some View {
        NavigationStack {
            ScrollView { Text("Existing conversation") }
                .navigationTitle("Chat")
                .onAppear { state.contentAppearances += 1 }
        }
        .cantripTabDrawer(
            isPresented: $state.isPresented,
            isEnabled: state.isEnabled,
            reclaimsUnusedTopSafeArea: reclaimsUnusedTopSafeArea
        ) {
            Text("Tabs")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    state.panelFrame = $0
                }
        }
    }
}

@MainActor
private final class MotionRebuildCounter {
    var shellBodyCount = 0
    var panelBodyCount = 0
}

private struct IsolatedMotionHarness: View {
    let motion: CantripDrawerMotion
    let counts: MotionRebuildCounter

    var body: some View {
        counts.shellBodyCount += 1
        return HStack(spacing: 0) {
            if motion.isMounted {
                IsolatedMotionPanel(counts: counts)
                    .frame(width: 288)
                    .modifier(CantripSideBySideRevealModifier(motion: motion, totalWidth: 288))
            }
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct IsolatedMotionPanel: View {
    let counts: MotionRebuildCounter

    var body: some View {
        counts.panelBodyCount += 1
        return Text("Sidebar")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private final class RowWidthTracker {
    var firstRowWidth: CGFloat = 0
    var lastRowWidth: CGFloat = 0
}

private struct FrozenTranscriptDragHarness: View {
    let motion: CantripDrawerMotion
    let paragraphs: [String]
    let tracker: RowWidthTracker

    var body: some View {
        HStack(spacing: 0) {
            if motion.isMounted {
                Color.gray
                    .frame(width: 288)
                    .modifier(CantripSideBySideRevealModifier(motion: motion, totalWidth: 288))
            }
            ChatTranscriptScrollView {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, text in
                    CantripMarkdownText(markdown: text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                            if index == 0 { tracker.firstRowWidth = w }
                            if index == paragraphs.count - 1 { tracker.lastRowWidth = w }
                        }
                }
            }
            .environment(\.cantripTranscriptWidthFreeze, motion.widthFreeze)
        }
    }
}
