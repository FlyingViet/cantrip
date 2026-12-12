import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class CantripPairingOnboardingTests: XCTestCase {
    private func makeUnpairedModel() throws -> CantripRemoteModel {
        let suite = "CantripPairingOnboardingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: ServerCredentialStore(
            read: { _ in nil },
            write: { _, _ in },
            remove: { _ in }
        ))
        return CantripRemoteModel(servers: store)
    }

    func testPairingOnboardingRendersCleanlyAcrossFoldedAndUnfoldedDuoLayouts() throws {
        let remote = try makeUnpairedModel()
        XCTAssertFalse(remote.isConfigured)

        let cases: [(name: String, width: CGFloat, height: CGFloat, traits: ChatDisplayTraits, size: DynamicTypeSize)] = [
            ("compact-320", 320, 640, ChatDisplayTraits(isFolded: true), .large),
            ("folded-duo-382", 382, 740, ChatDisplayTraits(isFolded: true), .accessibility3),
            ("unfolded-duo-upright-800", 800, 900, ChatDisplayTraits(isLandscape: false, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true), .large),
            ("unfolded-duo-upright-800-ax3", 800, 900, ChatDisplayTraits(isLandscape: false, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true), .accessibility3),
            ("unfolded-duo-landscape-960", 960, 700, ChatDisplayTraits(hasVerticalBar: true, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true), .large),
        ]

        for entry in cases {
            let root = CantripPairingOnboardingView(remote: remote, onDefer: {}, onOpenSettings: {})
                .environment(\.chatDisplayTraits, entry.traits)
                .environment(\.dynamicTypeSize, entry.size)
            let host = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: entry.width, height: entry.height))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()

            XCTAssertEqual(host.view.bounds.width, entry.width, accuracy: 1, "Width mismatch for \(entry.name)")
            XCTAssertEqual(host.view.bounds.height, entry.height, accuracy: 1, "Height mismatch for \(entry.name)")
            window.isHidden = true
        }
    }

    func testUnfoldedDuoOnboardingHingeMetricsStayClearOfCenterSeam() {
        let hinge = SettingsDuoSplitLayout.defaultHingeWidth
        let upright = SettingsDuoSplitLayout.metrics(totalWidth: 800, isLandscape: false, hingeWidth: hinge)
        XCTAssertEqual(upright.hingeGap, hinge)
        XCTAssertEqual(upright.hingeOriginX, (800 - hinge) / 2)
        XCTAssertEqual(upright.leadingWidth, (800 - hinge) / 2)
        XCTAssertEqual(upright.trailingWidth, (800 - hinge) / 2)
        XCTAssertEqual(upright.leadingWidth + upright.hingeGap + upright.trailingWidth, 800)
    }
}
