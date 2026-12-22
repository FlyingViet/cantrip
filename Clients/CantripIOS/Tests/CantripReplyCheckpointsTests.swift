import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// Context checkpoints in a reply are collapsed "Checkpoint, part N" rows, on the cases every client shares.
@MainActor
final class CantripReplyCheckpointsTests: XCTestCase {
    func testTheAppSplitsTheSharedCases() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Specs/turn-events/reply-checkpoints.v1.json")
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let cases = try XCTUnwrap(document["cases"] as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 10)
        for item in cases {
            let pieces = ReplyCheckpoints.pieces(in: try XCTUnwrap(item["reply"] as? String),
                                                 streaming: try XCTUnwrap(item["streaming"] as? Bool),
                                                 after: try XCTUnwrap(item["after"] as? Int))
            let plain = pieces.map { piece -> [String: Any] in
                switch piece {
                case .text(let text): ["text": text]
                case .checkpoint(let row): ["part": row.part, "checkpoint": row.text, "complete": row.complete]
                }
            }
            XCTAssertEqual(plain as NSArray, item["pieces"] as? NSArray, item["name"] as? String ?? "?")
        }
    }

    func testTheAnswersRowsAreNumberedAfterTheFoldedNotes() throws {
        let block = "```cantrip-checkpoint\nGoal: a\n```"
        let notes = "Halfway.\n\n\(block)"
        let done = try XCTUnwrap(CantripWorkFold.make(
            text: "\(notes)\n\nDone.\n\n\(block)", work: .init(noteBlocks: 2, notes: 2, steps: 3, hasAnswer: true), streaming: false))
        XCTAssertEqual(done.noteCheckpoints, 1)
        let running = try XCTUnwrap(CantripWorkFold.make(
            text: notes, work: .init(noteBlocks: 2, notes: 2, steps: 3, hasAnswer: false), streaming: true))
        XCTAssertEqual(running.checkpointsBeforeLatestNote, 0)
        XCTAssertEqual(running.latestNotePreview, "Checkpoint, part 1", "the Working row names it instead of quoting it")
    }

    /// Collapsed, the row is one line whatever the checkpoint's length; opened, it holds all of it.
    func testTheRowIsOneLineUntilOpened() throws {
        let long = (1...80).map { "Evidence line \($0)" }.joined(separator: "\n")
        func height(_ text: String, expanded: Bool) -> CGFloat {
            let host = UIHostingController(rootView: ReplyCheckpointRow(checkpoint: .init(part: 7, text: text, complete: true))
                .environment(\.replyCheckpointsExpanded, expanded).frame(width: 360))
            host.safeAreaRegions = []
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 4_000))
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true }
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            return host.sizeThatFits(in: CGSize(width: 360, height: 10_000)).height
        }
        let collapsed = height(long, expanded: false)
        XCTAssertLessThan(collapsed, 60)
        XCTAssertEqual(collapsed, height("Goal: a", expanded: false), accuracy: 1)
        XCTAssertGreaterThan(height(long, expanded: true), 1_000)
    }
}
