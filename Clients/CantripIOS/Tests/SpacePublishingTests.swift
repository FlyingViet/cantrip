import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// The Spaces screen's "Tabs That Can Publish" row and a Space's history, as iPhone lays them out.
@MainActor
final class SpacePublishingTests: XCTestCase {
    func testAMacWithoutThePermissionSaysNothingAboutIt() throws {
        let old = try JSONDecoder().decode(CantripSpacePublishers.self, from: Data(#"{"publishers":[]}"#.utf8))
        XCTAssertTrue(old.publishers.isEmpty)
        let remote = CantripRemoteModel()
        XCTAssertNil(remote.homeSpacePublisherCount, "the row is hidden until the Mac reports a count")
    }

    func testTheMacsQuestionIsReadFromItsReply() throws {
        let json = #"{"publishers":[],"asking":{"tabID":"T","title":"Pages","on":"Test Mac"}}"#
        let reply = try JSONDecoder().decode(CantripSpacePublishers.self, from: Data(json.utf8))
        XCTAssertEqual(reply.asking, .init(tabID: "T", title: "Pages", on: "Test Mac"))
        XCTAssertTrue(reply.publishers.isEmpty, "asking isn't allowing")
    }

    func testHistoryNamesThePublisherAndWhatChanged() throws {
        let json = """
        {"history":[{"bundleRevision":"B2","stateRevision":"S1","at":"2026-12-20T18:00:00Z",
          "by":{"kind":"tab","name":"Pages","tabID":"T"},"changes":["page","data","actions"]},
         {"bundleRevision":"B1","stateRevision":"S1","at":"2026-12-19T18:00:00Z",
          "by":{"kind":"background","name":"Background run"},"changes":["state"]}]}
        """
        let history = try JSONDecoder().decode(CantripSpaceHistory.self, from: Data(json.utf8)).history
        XCTAssertEqual(history.map(\.summary), ["Page, data sources, and actions updated", "Saved data updated"])
        XCTAssertEqual(history.map(\.publisherLine), ["Tab “Pages”", "Background run"])
        XCTAssertNotNil(history.first?.at)
    }

    func testTheRowIsTallEnoughToTapAndKeepsItsTitleAtLargeText() throws {
        for size in [DynamicTypeSize.large, .accessibility3] {
            let row = CantripSpacePublishersRow(count: 1) {}.frame(width: 358).environment(\.dynamicTypeSize, size)
                .environment(\.colorScheme, .dark).background(Color.black)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertGreaterThanOrEqual(image.size.height, 44)
            let shot = XCTAttachment(image: image)
            shot.name = "publishers-row-\(size)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}
