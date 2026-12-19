import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// A handoff whose run failed and whose tab resumed it, as the Mac Home window's chat shows it: the
/// same result card works again and then shows the resumed run's outcome, with the earlier failure
/// as a history line. With `HANDOFF_CARD_SHOTS` set (`make test-handoff-cards`), each state is
/// rendered in a real window and saved as a PNG.
@MainActor
final class HandoffResumeMacRenderTests: XCTestCase {
    func testResumedHandoffCardStatesAndHistory() throws {
        let now = Date(timeIntervalSince1970: 1_797_714_000)
        let clock = { (offset: TimeInterval) in now.addingTimeInterval(offset).formatted(date: .omitted, time: .shortened) }
        let history = "Failed \(clock(-900)) · resumed \(clock(-60))"
        let expected: [(CantripHandoffCardFixture, String, String?)] = [
            (.failed, "Failed in tab", nil), (.resumed, "Working in tab", history),
            (.done, "Done in tab", history), (.failedAgain, "Failed in tab", history),
        ]
        for (fixture, status, line) in expected {
            let result = fixture.result(now: now)
            XCTAssertEqual(CantripHandoffResultCard(result: result).statusText, status, fixture.rawValue)
            XCTAssertEqual(result.historyText(now: now), line, fixture.rawValue)
        }
        XCTAssertNil(CantripHandoffCardFixture.resumed.result(now: now).finishedAt, "a resumed handoff runs again")
        XCTAssertEqual(CantripHandoffCardFixture.resumed.result(now: now).detail, "", "the old error isn't its current state")

        // What the Mac sends: `history` beside the latest run's state. An older Mac sends none, and
        // an event kind this build doesn't know still shows.
        let time = now.timeIntervalSince1970
        let json = """
        {"delegationID":"d","tabID":"t","tabTitle":"Cantrip","summary":"Fix it","state":"working","detail":"",
         "startedAt":\(time - 7200),"updatedAt":\(time - 60),
         "history":[{"at":\(time - 900),"event":"failed"},{"at":\(time - 60),"event":"resumed"}]}
        """
        let decoded = try JSONDecoder().decode(CantripRemoteHandoffResult.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.state, .working)
        XCTAssertEqual(decoded.history?.map(\.event), ["failed", "resumed"])
        XCTAssertEqual(decoded.historyText(now: now), history)
        let older = try JSONDecoder().decode(CantripRemoteHandoffResult.self, from: Data(
            #"{"delegationID":"d","tabID":"t","state":"failed","detail":"The tab's run failed.","finishedAt":1}"#.utf8))
        XCTAssertEqual(older.state, .failed)
        XCTAssertNil(older.historyText(now: now), "a failure nobody resumed has no history line")
        let newer = try JSONDecoder().decode(CantripRemoteHandoffResult.self, from: Data(
            #"{"delegationID":"d","tabID":"t","state":"working","detail":"","history":[{"at":\#(time - 900),"event":"retried"}]}"#.utf8))
        XCTAssertEqual(newer.historyText(now: now), "Retried \(clock(-900))")
        // An event from another day carries its date.
        let nextDay = try XCTUnwrap(decoded.historyText(now: now.addingTimeInterval(2 * 86_400)))
        XCTAssertTrue(nextDay.hasPrefix("Failed ") && nextDay != history, nextDay)
    }

    func testMacHomeWindowScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["HANDOFF_CARD_SHOTS"], !path.isEmpty else {
            throw XCTSkip("Set HANDOFF_CARD_SHOTS (make test-handoff-cards) to save the Mac Home card screenshots.")
        }
        let outDir = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for fixture in CantripHandoffCardFixture.allCases {
            let view = CantripHandoffCardFixtureScreen(fixture: fixture).preferredColorScheme(.dark)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.contentViewController = NSHostingController(rootView: view)
            window.appearance = NSAppearance(named: .darkAqua)
            window.title = "Cantrip Home"
            window.setContentSize(NSSize(width: 760, height: 420))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let rootView = try XCTUnwrap(window.contentView)
            let rep = try XCTUnwrap(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
            rootView.cacheDisplay(in: rootView.bounds, to: rep)
            let url = outDir.appendingPathComponent("mac-home-handoff-\(fixture.rawValue).png")
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
            XCTAssertGreaterThan(rep.pixelsWide, 700)
            print("HANDOFF_CARD_SHOT \(url.path)")
        }
    }
}
