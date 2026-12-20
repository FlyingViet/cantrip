import Foundation
import XCTest
@testable import Hermes

/// Tab lists: formatters are made once, each row gets its neighbours from one pass over the
/// shown order, and a row is redrawn only when something it shows changes.
final class CantripTabRowContentTests: XCTestCase {
    private func tab(_ id: String, title: String = "Example tab") -> CantripRemoteSession {
        CantripRemoteSession(id: id, title: title, workdir: "/tmp", isStreaming: false, canResume: false,
                             councilMode: false, queuedCount: 0, status: nil, messages: nil,
                             supportsImageAttachments: true, queued: nil)
    }

    /// `formatWaitDeadline` as it was: a new formatter per call.
    private func referenceDeadline(_ date: Date, now: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else {
            formatter.setLocalizedDateFormatFromTemplate("MMMd jm")
        }
        return formatter.string(from: date)
    }

    func testWaitDeadlineReusesItsFormattersAndFormatsAsBefore() {
        let formatters = CantripSharedFormatters.shared
        formatters.reset()
        let before = formatters.built
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        for calendar in [Calendar.current, utc, tokyo] {
            for hours in stride(from: -30.0, through: 60.0, by: 1.5) {
                let date = now.addingTimeInterval(hours * 3_600)
                XCTAssertEqual(CantripRemoteSession.formatWaitDeadline(date, now: now, calendar: calendar),
                               referenceDeadline(date, now: now, calendar: calendar),
                               "\(hours) h from now in \(calendar.timeZone.identifier)")
            }
        }
        let built = formatters.built - before
        XCTAssertGreaterThanOrEqual(built, 2, "The deadline goes through the shared formatters")
        XCTAssertLessThanOrEqual(built, 6, "Two per calendar (today, another day), however many deadlines")

        // For the record, not asserted: what a deadline costs with a new formatter and with the shared one.
        let clock = ContinuousClock()
        let fresh = clock.measure { for _ in 0..<500 { _ = referenceDeadline(now, now: now, calendar: utc) } }
        let shared = clock.measure {
            for _ in 0..<500 { _ = CantripRemoteSession.formatWaitDeadline(now, now: now, calendar: utc) }
        }
        print("DEADLINE-TIMING 500 calls: new formatter each \(fresh), shared \(shared)")

        // A change of region, 12/24-hour setting or time zone starts over with fresh formatters.
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        _ = CantripRemoteSession.formatWaitDeadline(now, now: now, calendar: utc)
        XCTAssertEqual(formatters.built - before, built + 1)
    }

    func testSpokenAgeReusesOneFormatterAndReadsAsBefore() {
        let formatters = CantripSharedFormatters.shared
        formatters.reset()
        let before = formatters.built
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let reference = RelativeDateTimeFormatter()
        reference.unitsStyle = .full
        for seconds in [61.0, 300, 3_599, 7_200, 90_000, 700_000, 3_000_000] {
            let date = now.addingTimeInterval(-seconds)
            XCTAssertEqual(CantripRelativeTime.spoken(date, now: now),
                           reference.localizedString(for: date, relativeTo: now))
        }
        XCTAssertEqual(CantripRelativeTime.spoken(now.addingTimeInterval(-10), now: now), "just now")
        XCTAssertEqual(formatters.built - before, 1)
    }

    func testEachRowsNeighboursMatchItsPlaceInTheShownOrder() {
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        for _ in 0..<200 {
            // Sometimes a tab is listed twice; it counts where it first shows.
            let order = (0..<next(9)).map { _ in "tab-\(next(6))" }
            let moves = CantripTabMoveTargets(ids: order)
            for id in Set(order + ["tab-missing"]) {
                let index = order.firstIndex(of: id)
                XCTAssertEqual(moves[id]?.above, index.flatMap { $0 > 0 ? order[$0 - 1] : nil }, "\(order) \(id)")
                XCTAssertEqual(moves[id]?.below, index.flatMap { $0 < order.count - 1 ? order[$0 + 1] : nil },
                               "\(order) \(id)")
                XCTAssertEqual(moves[id] == nil, index == nil)
            }
        }
        XCTAssertNil(CantripTabMoveTargets.none["tab-1"])
    }

    func testRowContentIsEqualUntilSomethingItShowsChanges() {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        var base = tab("a")
        base.lastActivityAt = now.timeIntervalSince1970 - 300
        base.preview = "Example outcome"
        let content = CantripTabRowContent(base, now: now)
        XCTAssertEqual(content.title, "Example tab")
        XCTAssertEqual(content.indicator, .idle)
        XCTAssertEqual(content.help, "Example outcome")
        XCTAssertEqual(content.accessibilityLabel, CantripSessionPicker.accessibilityTitle(for: base))
        XCTAssertTrue(content.accessibilityValue.hasPrefix("Example outcome, "), content.accessibilityValue)

        // The same tab from the next poll, and changes to things a row doesn't show.
        var same = tab("a")
        same.lastActivityAt = base.lastActivityAt
        same.preview = base.preview
        same.sectionID = "section-1"
        same.supportsTabReordering = true
        XCTAssertEqual(CantripTabRowContent(same, now: now), content)
        XCTAssertEqual(CantripTabRowContent(base, now: now.addingTimeInterval(20)), content,
                       "The spoken age reads the same within the minute")

        func changed(_ change: (inout CantripRemoteSession) -> Void, _ what: String, line: UInt = #line) {
            var session = base
            change(&session)
            XCTAssertNotEqual(CantripTabRowContent(session, now: now), content, what, line: line)
        }
        changed({ $0 = self.tab("a", title: "Renamed") }, "title")
        changed({ $0.isStreaming = true }, "working")
        changed({ $0.status = "Running tests"; $0.preview = nil }, "status line")
        changed({ $0.preview = "Another outcome" }, "latest outcome")
        changed({ $0.pendingInputCount = 1 }, "needs input")
        changed({ $0.queuedCount = 2 }, "queued")
        changed({ $0.isWaiting = true; $0.activeWaitCount = 1; $0.activeWaitTitles = ["Wait for build"] }, "waiting")
        changed({ $0.backgroundTaskCount = 2 }, "background tasks")
        changed({ $0.isLocalPrivate = true }, "private")
        changed({ $0.isLocked = true }, "locked")
        changed({ $0.parentID = "parent" }, "child tab")
        changed({ $0.lastActivityAt = now.timeIntervalSince1970 - 30 }, "last activity")
        XCTAssertNotEqual(CantripTabRowContent(base, now: now.addingTimeInterval(120)), content,
                          "The spoken age moves on with the clock")

        var waiting = base
        waiting.isWaiting = true
        waiting.activeWaitCount = 1
        waiting.activeWaitTitles = ["Wait for build"]
        waiting.activeWaitUntil = now.timeIntervalSince1970 + 3_600
        let detail = CantripTabRowContent(waiting, now: now).detail
        XCTAssertEqual(detail, CantripTabRowText.detail(for: waiting, now: now))
        XCTAssertEqual(detail?.isWaiting, true)
        XCTAssertEqual(CantripTabRowContent(waiting, now: now).indicator, .waiting)
    }
}
