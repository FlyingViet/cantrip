import Foundation
import XCTest
@testable import Cantrip

/// Claude Code reports its session's running total with each turn. Cantrip took it for the turn's
/// cost, so consecutive turns were logged at 238.93, 239.80 and 240.61 USD and a day at 21,590.
final class ClaudeTurnCostXCTests: XCTestCase {
    private func assertCosts(_ costs: [Double?], _ expected: [Double?], line: UInt = #line) {
        XCTAssertEqual(costs.count, expected.count, line: line)
        for (index, pair) in zip(costs, expected).enumerated() {
            switch pair {
            case (nil, nil): break
            case let (cost?, wanted?): XCTAssertEqual(cost, wanted, accuracy: 0.0001, "turn \(index + 1)", line: line)
            default: XCTFail("turn \(index + 1): \(String(describing: pair.0)), expected \(String(describing: pair.1))", line: line)
            }
        }
    }

    private func result(_ total: Double, tokens: Int? = nil, turn: Int = 0) -> [String: Any] {
        var result: [String: Any] = ["type": "result", "total_cost_usd": total]
        if let tokens {
            result["modelUsage"] = ["m": ["inputTokens": tokens]]
            result["usage"] = ["input_tokens": turn]
        }
        return result
    }

    /// The recorded totals: a resumed session whose earlier total isn't known, then two turns, then a
    /// process that starts again from zero.
    func testRunningTotalsRecordOnlyEachTurnsOwnCost() {
        var ledger = ClaudeCostLedger()
        ledger.processStarted(resuming: "s")
        var costs = [238.93, 239.80, 240.61].map { ledger.turnCost(of: result($0), session: "s") }
        ledger.processStarted(resuming: nil)
        costs += [1.57, 2.00].map { ledger.turnCost(of: result($0), session: "t") }
        print("[measured] turn costs from 238.93, 239.80, 240.61, restart, 1.57, 2.00:", costs.map { $0.map { String(format: "%.2f", $0) } ?? "unknown" })
        assertCosts(costs, [nil, 0.87, 0.81, 1.57, 0.43])
        // Negative control: the total taken as the turn's cost, as before.
        XCTAssertGreaterThan([238.93, 239.80, 240.61].reduce(0, +), 700)
    }

    func testAResumedProcessContinuesTheSavedTotal() throws {
        var ledger = ClaudeCostLedger()
        ledger.processStarted(resuming: nil)
        var costs = [ledger.turnCost(of: result(2, tokens: 100, turn: 100), session: "s")]
        // Cantrip restarts too: the ledger comes back from its saved form.
        ledger = try JSONDecoder().decode(ClaudeCostLedger.self, from: JSONEncoder().encode(ledger))
        ledger.processStarted(resuming: "s")
        costs.append(ledger.turnCost(of: result(5, tokens: 250, turn: 150), session: "s"))
        // Killed: its 5 was never saved, so the next process continues from 2, and its total is still
        // above the last one seen. Only the tokens tell the two apart.
        ledger.processStarted(resuming: "s")
        costs.append(ledger.turnCost(of: result(6, tokens: 300, turn: 200), session: "s"))
        // A process that restored nothing.
        ledger.processStarted(resuming: "s")
        costs.append(ledger.turnCost(of: result(7, tokens: 220, turn: 210), session: "s"))
        assertCosts(costs, [2, 3, 4, 7])
    }

    func testClearStartsANewCountInTheSameProcess() {
        var ledger = ClaudeCostLedger()
        ledger.processStarted(resuming: nil)
        assertCosts([
            ledger.turnCost(of: result(3, tokens: 100, turn: 100), session: "s"),
            ledger.turnCost(of: result(0), session: "cleared"),
            ledger.turnCost(of: result(4, tokens: 50, turn: 50), session: "cleared"),
        ], [3, 0, 4])
    }

    // MARK: Through the real session, backend process and records

    @MainActor
    private func ask(_ tab: ChatSession, _ text: String) async throws {
        tab.send(text)
        let deadline = Date().addingTimeInterval(30)
        while !tab.isStreaming, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        while tab.isStreaming, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(tab.isStreaming)
        XCTAssertNil(tab.messages.last { $0.role == .error }?.text)
    }

    @MainActor
    func testTurnRecordsAndDailyTotalsHoldEachTurnsOwnCost() async throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        // The session was at 238.93 before Cantrip followed its costs.
        let claude = try ScriptedClaude([
            .init(costs: [0.50]), .init(costs: [0.87]), .init(costs: [0.81]), .init(costs: [0.30, 0.20], killedAfter: true),
            .init(costs: [0.40]), .init(costs: [0.25]),
        ], savedTotal: 238.43)
        defer { claude.finish() }
        let id = UUID(), key = TabDefaults.claudeSession(id)
        UserDefaults.standard.set("session-1", forKey: key)
        defer { TabDefaults.removeAll(for: id) }
        let since = Date().addingTimeInterval(-1)
        let before = UsageTracker.shared.summary(days: 1)[BackendKind.claudeCode.rawValue]?.costUSD ?? 0
        var tab = ChatSession(id: id)
        defer { tab.cancel() }
        for text in ["one", "two", "three", "four"] { try await ask(tab, text) }
        // The fourth turn's process was killed, so a resumed one starts from the total from before
        // Cantrip followed it: unknown again, not 238.83. Then Cantrip itself restarts.
        try await ask(tab, "five")
        tab.claudeCode.terminateProcessForShutdown()
        tab = ChatSession(id: id)
        try await ask(tab, "six")

        // Only this tab's: another test's turn may have ended just before.
        let store = HarnessTelemetryStore.shared, tabKey = store.anonymizedID(id.uuidString, prefix: "tab")
        let records = store.loadRecords(since: since).filter { $0.kind == .turn && $0.tabKey == tabKey }
        print("[measured] turn records:", records.map { $0.costUSD.map { String(format: "%.2f", $0) } ?? "unknown" })
        assertCosts(records.map(\.costUSD), [nil, 0.87, 0.81, 0.50, nil, 0.25])
        XCTAssertEqual(records.compactMap(\.costBasis), Array(repeating: "turn", count: 4))
        let after = try XCTUnwrap(UsageTracker.shared.summary(days: 1)[BackendKind.claudeCode.rawValue]).costUSD
        XCTAssertEqual(after - before, 2.43, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(claude.starts, 3)
    }

    // MARK: History

    func testOldDailyCostsStayButAreNotCounted() throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        let defaults = UserDefaults.standard
        let day = ISODate.localDay(Date())
        let keys = ["usageDaily": BackendKind.claudeCode.rawValue, "usageTierDaily": "deep"]
        let saved = keys.keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        for (key, row) in keys { defaults.set([day: [row: ["q": 90, "cost": 21_590.0, "in": 5, "out": 6]]], forKey: key) }
        let tracker = UsageTracker()
        XCTAssertEqual(tracker.summary(days: 7)[BackendKind.claudeCode.rawValue]?.costUSD, 0)
        XCTAssertEqual(tracker.summary(days: 7)[BackendKind.claudeCode.rawValue]?.queries, 90)
        tracker.recordCost(backend: .claudeCode, tier: .deep, costUSD: 0.81, inputTokens: 10, outputTokens: 1)
        XCTAssertEqual(try XCTUnwrap(tracker.summary(days: 7)[BackendKind.claudeCode.rawValue]).costUSD, 0.81, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(tracker.tierSummary(days: 7)["deep"]).costUSD, 0.81, accuracy: 0.0001)
        for (key, row) in keys {
            let store = defaults.dictionary(forKey: key) as? [String: [String: [String: Any]]]
            XCTAssertEqual(store?[day]?[row]?["cost"] as? Double, 21_590, "the old figure is kept as it was")
        }
    }

    private func telemetryStore(_ name: String, rows: [String]) throws -> HarnessTelemetryStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("telemetry.jsonl")
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return HarnessTelemetryStore(fileURL: file, keyURL: folder.appendingPathComponent("key"))
    }

    /// `--days 1` and `--days 7` printed the same cost, because only the newest turns held one of
    /// their own. The line now says how many turns its cost covers, and each day shows its own.
    func testTheCostLineSaysWhichTurnsItCovers() throws {
        let now = Date(), stamp = ISO8601DateFormatter()
        func row(_ daysAgo: Double, _ cost: Double, basis: Bool, run: String) -> String {
            #"{"schemaVersion":2,"kind":"turn","timestamp":"\#(stamp.string(from: now.addingTimeInterval(-daysAgo * 86_400)))","#
                + #""backend":"claude","succeeded":true,"runKey":"\#(run)","costUSD":\#(cost)\#(basis ? #","costBasis":"turn""# : "")}"#
        }
        let store = try telemetryStore("cost-window", rows: [
            row(5, 900, basis: false, run: "a"), row(3, 2, basis: true, run: "b"), row(3, 950, basis: false, run: "c"),
            row(0.01, 1.5, basis: true, run: "d"), row(0.005, 0.5, basis: true, run: "e"),
        ])
        func lines(_ days: Int) -> [String] {
            CantripCLI.formatTelemetrySummary(store.summary(days: days, now: now)).components(separatedBy: "\n")
        }
        func line(_ days: Int, _ text: String) throws -> String {
            try XCTUnwrap(lines(days).first { $0.contains(text) }, "no \"\(text)\" for \(days) days")
        }
        XCTAssertTrue(try line(1, "Cost: ").contains("Cost: $2.00 for 2 of 2 turns (per successful run: $1.00)"))
        XCTAssertTrue(try line(7, "Cost: ").contains("Cost: $4.00 for 3 of 5 turns (per successful run: $1.33)"))
        let byDay = try line(7, "Cost by day: ")
        XCTAssertTrue(byDay.contains(" n/a (0 of 1 turns)"), byDay)
        XCTAssertTrue(byDay.contains(" $2.00 (1 of 2 turns)"), byDay)
    }

    /// The file was cut to its newer half at 4 MB, about three busy days, so a 7-day summary lost turns.
    func testAWeekOfTurnsIsKeptWhenTheFileIsTrimmed() throws {
        let now = Date(), stamp = ISO8601DateFormatter(), padding = String(repeating: "x", count: 9_000)
        let rows = (0..<600).map { index in
            let age = 12 * 86_400 * Double(600 - index) / 600
            return #"{"schemaVersion":2,"kind":"turn","timestamp":"\#(stamp.string(from: now.addingTimeInterval(-age)))","#
                + #""backend":"claude","runKey":"r\#(index)","padding":"\#(padding)"}"#
        }
        let store = try telemetryStore("retention", rows: rows)
        let week = now.addingTimeInterval(-7 * 86_400)
        let before = store.loadRecords(since: week).count
        XCTAssertTrue((349...351).contains(before), "\(before)")
        store.recordGate(gateID: "gate", tier: "inner", status: "pass", durationMS: 1, timestamp: now)
        XCTAssertEqual(store.loadRecords(since: week).count, before + 1)
        XCTAssertLessThan(store.loadRecords(since: .distantPast).count, 480, "rows older than the kept days are gone")
    }

    func testOldTurnRecordsWithARunningTotalAreLeftOutOfTotals() throws {
        func record(_ json: String) throws -> HarnessTelemetryRecord {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(HarnessTelemetryRecord.self, from: Data(json.utf8))
        }
        let base = #""schemaVersion":2,"kind":"turn","timestamp":"2026-12-21T16:38:59Z""#
        XCTAssertNil(try record("{\(base),\"backend\":\"claude\",\"costUSD\":264.3}").turnCostUSD)
        // Claude's total on a run another backend finished.
        XCTAssertNil(try record("{\(base),\"backend\":\"codex\",\"fallbackCount\":3,\"costUSD\":26.3}").turnCostUSD)
        XCTAssertEqual(try record("{\(base),\"backend\":\"claude\",\"costUSD\":0.81,\"costBasis\":\"turn\"}").turnCostUSD, 0.81)
        XCTAssertEqual(try record("{\(base),\"backend\":\"localModel\",\"costUSD\":0.02}").turnCostUSD, 0.02)
    }
}
