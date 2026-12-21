import XCTest
@testable import Hermes

/// "Checks running" (`checksRunning` / `checksDetail` from the Mac): a tab whose child merges, or
/// whose own merge gates run, sorts under Active with its own dot and label on iPhone, iPhone Duo,
/// iPad and the Mac Home window (all draw tabs from this shared code).
@MainActor
final class CantripTabChecksStateTests: XCTestCase {
    private func decode(_ json: String) throws -> CantripRemoteSession {
        try JSONDecoder().decode(CantripRemoteSession.self, from: Data(json.utf8))
    }

    private func tab(_ id: String, _ title: String, extra: String = "") throws -> CantripRemoteSession {
        // `extra` may set isStreaming; otherwise the tab is idle (no duplicate keys).
        let streaming = extra.contains("\"isStreaming\"") ? "" : ",\"isStreaming\":false"
        return try decode("""
        {"id":"\(id)","title":"\(title)","workdir":"/tmp","canResume":false,
         "councilMode":false,"queuedCount":0\(streaming)\(extra)}
        """)
    }

    func testChecksRunningSortsUnderActiveWithItsOwnDotAndLabel() throws {
        let parentID = "70000000-0000-0000-0000-000000000001"
        let parent = try tab(parentID, "Cantrip", extra: #","childMergeHold":true,"checksRunning":true,"checksDetail":"Child tab “Collapse reasoning step” · Merging · running checks (iOS launch gate)""#)
        let child = try tab("70000000-0000-0000-0000-000000000002", "Collapse reasoning step",
                            extra: #","parentID":"\#(parentID)","checksRunning":true,"checksDetail":"Merging · running checks (iOS launch gate)","child":{"state":"finished","title":"Collapse reasoning step","parentTitle":"Cantrip","statusLine":"Merging · running checks (iOS launch gate)"}"#)
        let idle = try tab("70000000-0000-0000-0000-000000000003", "Old Notes")

        XCTAssertTrue(parent.isRunningChecks)
        XCTAssertTrue(child.isRunningChecks)
        XCTAssertFalse(idle.isRunningChecks)

        // Grouping: Active, not Idle (the Dec 19 bug: both showed Idle).
        let result = CantripTabActivityPartition.partition([idle, parent, child], selectedID: nil)
        XCTAssertEqual(result.active.map(\.id), [parent.id, child.id])
        XCTAssertEqual(result.idle.map(\.id), [idle.id])
        // A collapsed section still shows them.
        let group = CantripTabGrouping.Group(id: "loose", name: "Tabs", sessions: [idle, parent, child], section: nil)
        XCTAssertEqual(CantripTabGrouping.visible(group, collapsed: true, selectedID: nil).map(\.id), [parent.id, child.id])

        // Dot, header label and row line.
        XCTAssertEqual(CantripTabStatusIndicator.Kind(child), .checks)
        XCTAssertEqual(CantripTabStatusIndicator.Kind(idle), .idle)
        XCTAssertEqual(CantripTabRowText.state(for: child, connection: .connected), .init(text: "Checks running", isActive: true))
        XCTAssertEqual(CantripTabRowText.detail(for: child), .init(text: "Merging · running checks (iOS launch gate)", isActive: true))
        XCTAssertEqual(CantripTabRowText.detail(for: parent)?.text,
                       "Child tab “Collapse reasoning step” · Merging · running checks (iOS launch gate)")
        XCTAssertEqual(child.child?.statusLine, "Merging · running checks (iOS launch gate)",
                       "the retry's running state, not the old failure")
        XCTAssertEqual(CantripSessionPicker.accessibilityTitle(for: parent), "Cantrip, Checks running")
        XCTAssertEqual(CantripSessionPicker.statusSummary(for: parent), "Checks running")
        XCTAssertEqual(CantripTabRowContent(child).indicator, .checks)
    }

    func testPrecedenceKeepsWaitingDistinctAndOlderMacsIdle() throws {
        // Working and Needs input outrank Checks running.
        let working = try tab("71000000-0000-0000-0000-000000000001", "W", extra: #","isStreaming":true,"checksRunning":true"#)
        XCTAssertFalse(working.isRunningChecks)
        XCTAssertEqual(CantripTabStatusIndicator.Kind(working), .working)
        var asking = try tab("71000000-0000-0000-0000-000000000002", "A", extra: #","checksRunning":true"#)
        asking.pendingInputCount = 1
        XCTAssertEqual(CantripTabStatusIndicator.Kind(asking), .needsInput)

        // Checks running outranks a registered wait; the wait shows again once checks end.
        let checksAndWait = try tab("71000000-0000-0000-0000-000000000003", "C",
                                    extra: #","checksRunning":true,"isWaiting":true,"activeWaitCount":1,"activeWaitTitles":["Bench"]"#)
        XCTAssertTrue(checksAndWait.isRunningChecks)
        XCTAssertFalse(checksAndWait.isWaitingOnWait)
        XCTAssertEqual(CantripTabStatusIndicator.Kind(checksAndWait), .checks)
        XCTAssertEqual(CantripTabRowText.detail(for: checksAndWait)?.text, "Checks running", "no detail: the plain label")
        let waitOnly = try tab("71000000-0000-0000-0000-000000000004", "D",
                               extra: #","isWaiting":true,"activeWaitCount":1,"activeWaitTitles":["Bench"]"#)
        XCTAssertEqual(CantripTabStatusIndicator.Kind(waitOnly), .waiting)
        XCTAssertEqual(CantripTabRowText.state(for: waitOnly, connection: .connected),
                       .init(text: "Waiting", isActive: false, isWaiting: true))
        XCTAssertEqual(CantripHomeTabCounts.waiting(in: [checksAndWait, waitOnly]), 1)

        // An older Mac never sends the field: nothing changes.
        let legacy = try tab("71000000-0000-0000-0000-000000000005", "Legacy", extra: #","childMergeHold":true"#)
        XCTAssertFalse(legacy.isRunningChecks)
        XCTAssertEqual(CantripTabStatusIndicator.Kind(legacy), .idle)
    }

    func testStatusStreamStartsAndClearsChecks() throws {
        var row = try tab("72000000-0000-0000-0000-000000000001", "Cantrip")
        func entry(_ running: Bool, _ detail: String?) -> CantripSSEEvent.SessionStatusEntry {
            .init(id: row.id, isStreaming: false, queuedCount: 0, pendingInputCount: 0, isWaiting: false,
                  activeWaitCount: 0, status: nil, historyRevision: nil, latestSeq: nil,
                  checksRunning: running, checksDetail: detail)
        }
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(entry(true, "Merging · running checks (make check)"), to: &row), .visible)
        XCTAssertTrue(row.isRunningChecks)
        XCTAssertEqual(row.checksSummary, "Merging · running checks (make check)")
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(entry(true, "Merging · running checks (make check)"), to: &row), .none)
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(entry(false, nil), to: &row), .visible)
        XCTAssertFalse(row.isRunningChecks)
        XCTAssertNil(row.checksDetail)
    }
}
