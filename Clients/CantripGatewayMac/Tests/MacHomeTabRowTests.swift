import SwiftUI
import XCTest
@testable import Hermes

/// The Mac sidebar's tab row is equal, and so not redrawn, until something it shows changes.
final class MacHomeTabRowTests: XCTestCase {
    private func tab(_ title: String = "Example tab") -> CantripRemoteSession {
        var session = CantripRemoteSession(id: "a", title: title, workdir: "/tmp", isStreaming: false,
                                           canResume: false, councilMode: false, queuedCount: 0, status: nil,
                                           messages: nil, supportsImageAttachments: true, queued: nil)
        session.preview = "Example outcome"
        return session
    }

    func testRowIsEqualAcrossPollsUntilWhatItShowsChanges() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let row = MacHomeTabRow(session: tab(), isSelected: false, now: now)
        var polled = tab()
        polled.sectionID = "section-1"
        XCTAssertEqual(MacHomeTabRow(session: polled, isSelected: false, now: now.addingTimeInterval(5)), row,
                       "The next poll's copy of the same tab is the same row")
        XCTAssertNotEqual(MacHomeTabRow(session: tab(), isSelected: true, now: now), row)
        XCTAssertNotEqual(MacHomeTabRow(session: tab("Renamed"), isSelected: false, now: now), row)
        var working = tab()
        working.isStreaming = true
        working.status = "Running tests"
        XCTAssertNotEqual(MacHomeTabRow(session: working, isSelected: false, now: now), row)
        XCTAssertEqual(row.content.help, "Example outcome")
    }

    func testStackedChildTabRowShowsStackedOnLabel() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        var stacked = tab("Beta consumer")
        stacked.parentID = "parent-1"
        stacked.child = CantripRemoteChildTab(
            state: .working,
            title: "Beta consumer",
            parentTitle: "Cantrip",
            statusLine: "Working",
            branch: "cantrip/child/beta-consumer",
            baseBranch: "origin/main",
            repoName: "Cantrip",
            stackedOnID: "child-a",
            stackedOnTitle: "Alpha parser",
            stackedOnBranch: "cantrip/child/alpha-parser"
        )
        let row = MacHomeTabRow(session: stacked, isSelected: false, now: now)
        XCTAssertEqual(row.content.stackedBadge, "stacked on Alpha parser")
        XCTAssertTrue(row.content.help.contains("stacked on Alpha parser"), row.content.help)
        XCTAssertTrue(row.content.accessibilityLabel.contains("stacked on Alpha parser"), row.content.accessibilityLabel)
        print("MAC_CLIENT_STACKED: badge=\(row.content.stackedBadge ?? "") help=\(row.content.help)")
    }
}
