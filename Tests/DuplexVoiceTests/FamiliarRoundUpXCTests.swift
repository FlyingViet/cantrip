import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Familiar notifications: at most 3 a day per island, none from 10 PM to 8 AM, held notes go into
/// Pip's 8 AM round-up, and each bot's autonomy persists. Runs the real HomeSuggestions budget.
@MainActor
final class FamiliarRoundUpXCTests: XCTestCase {
    private var directory: URL!
    private var calendar = Calendar(identifier: .gregorian)
    private var pushes: [(title: String, body: String)] = []
    private var notified: [(title: String, body: String)] = []
    private var roundUps: FamiliarRoundUps!
    private let ledger = SpecialistAgent(name: "Ledger", ownedTaskIDs: [UUID()])
    private let sprout = SpecialistAgent(name: "Sprout", ownedTaskIDs: [UUID()])
    private var saved: (([CantripHomeTask]), [HomeSpace])?

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("roundups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = HomeSuggestions.shared
        store.reset(loading: true)
        store.tasks = { [] }
        store.spaces = { [] }
        _ = try store.updateConfig(.init(enabled: false, intervalMinutes: nil, quietHoursStart: 22, quietHoursEnd: 8,
                                         dailyPushLimit: 3, focusGoals: nil, model: nil, clearModel: nil))
        store.onHighUrgencySuggestionPush = { [unowned self] _, title, body in pushes.append((title, body)) }
        roundUps = makeRoundUps()
    }

    override func tearDown() async throws {
        let store = HomeSuggestions.shared
        store.onHighUrgencySuggestionPush = nil
        store.noteAutonomy = nil
        store.onHighUrgencySuggestionHeld = nil
        store.reset()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeRoundUps() -> FamiliarRoundUps {
        let r = FamiliarRoundUps(fileURL: directory.appendingPathComponent("familiar-roundups.json"))
        r.agents = { [ledger, sprout] in [ledger, sprout] }
        r.pipName = { "Pip" }
        r.onNotify = { [unowned self] title, body, _ in notified.append((title, body)) }
        r.attach()
        return r
    }

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    @discardableResult
    private func note(_ key: String, at date: Date, from bot: SpecialistAgent? = nil) throws -> HomeSuggestion? {
        let proposal = HomeSuggestionProposal(topicKey: key, category: "task", title: "Note \(key)", summary: "About \(key).",
                                              whyNow: nil, urgency: "high", expiresInHours: 48, private: false,
                                              action: .init(kind: "ask", label: "Look", prompt: "Look at \(key)"))
        return try HomeSuggestions.shared.apply(proposal, sourceTaskID: bot?.ownedTaskIDs.first, now: date, calendar: calendar).suggestion
    }

    /// Every notification this island sent: knocks plus round-ups.
    private var sent: Int { pushes.count + notified.count }

    func testAtMostThreeNotificationsADay() throws {
        XCTAssertNotNil(roundUps.tick(now: at(5, 8), calendar: calendar), "Morning round-up runs")
        XCTAssertEqual(sent, 0, "An empty morning round-up stays silent")
        for (i, hour) in [9, 10, 11, 12, 13, 15, 18, 21].enumerated() {
            try note("day-\(i)", at: at(5, hour))
        }
        XCTAssertEqual(sent, 3, "Only 3 of 8 urgent notes notify")
        XCTAssertEqual(roundUps.state.held.count, 5, "The rest wait for a round-up")
        XCTAssertFalse(HomeSuggestions.shared.claimPush(now: at(5, 21, 30), calendar: calendar), "No fourth notification")
        XCTAssertEqual(HomeSuggestions.shared.pushesSent(now: at(5, 21, 30), calendar: calendar), 3)
        // The next day starts a fresh budget; the round-up is one of its 3.
        roundUps.tick(now: at(6, 8), calendar: calendar)
        XCTAssertEqual(notified.count, 1)
        for i in 0..<4 { try note("next-\(i)", at: at(6, 9 + i)) }
        XCTAssertEqual(HomeSuggestions.shared.pushesSent(now: at(6, 13), calendar: calendar), 3,
                       "Round-up + 2 knocks = the day's 3")
        XCTAssertEqual(sent, 6)
    }

    func testNothingFromTenPMToEightAM() throws {
        for (i, date) in [at(5, 22), at(5, 23, 30), at(6, 0, 15), at(6, 3), at(6, 7, 59)].enumerated() {
            try note("night-\(i)", at: date)
            roundUps.tick(now: date, calendar: calendar)
            XCTAssertFalse(HomeSuggestions.shared.claimPush(now: date, calendar: calendar), "No push at \(date)")
        }
        XCTAssertEqual(sent, 0, "Nothing notifies during quiet hours")
        let evening = try XCTUnwrap(roundUps.state.recent.first { $0.kind == .evening })
        XCTAssertFalse(evening.pushed, "The 10 PM round-up shows in the app without a notification")
        XCTAssertEqual(roundUps.state.held.count, 5, "Everything is held for the morning")
    }

    func testHeldNotesGoIntoTheEightAMRoundUp() throws {
        try note("late", at: at(5, 22, 40))
        try note("overnight", at: at(6, 2))
        try note("dawn", at: at(6, 7, 30))
        XCTAssertNil(roundUps.tick(now: at(6, 7, 59), calendar: calendar), "No round-up before 8")
        let morning = try XCTUnwrap(roundUps.tick(now: at(6, 8), calendar: calendar))
        XCTAssertEqual(morning.kind, .morning)
        XCTAssertEqual(morning.notes.map(\.title), ["Note late", "Note overnight", "Note dawn"])
        XCTAssertTrue(morning.pushed)
        XCTAssertEqual(notified.count, 1)
        XCTAssertEqual(notified.first?.title, "Pip’s morning round-up")
        XCTAssertEqual(notified.first?.body, "3 notes: Note late · Note overnight · Note dawn")
        XCTAssertTrue(roundUps.state.held.isEmpty, "Delivered notes leave the queue")
        XCTAssertNil(roundUps.tick(now: at(6, 8, 5), calendar: calendar), "One morning round-up a day")
    }

    /// Recorder for the gate's diff-familiar-roundup-decisions: drives the real budget and round-ups
    /// through three days of ticks every 20 minutes and seeded notes from bots of each autonomy,
    /// and writes every outcome for the Python reference to check.
    func testRecordsDecisionsForTheGate() throws {
        let wayfarer = SpecialistAgent(name: "Wayfarer", ownedTaskIDs: [UUID()])
        roundUps.agents = { [ledger, sprout] in [ledger, sprout, wayfarer] }
        try roundUps.setAutonomy(.roundUps, for: ledger.id.uuidString)
        try roundUps.setAutonomy(.quiet, for: sprout.id.uuidString)
        let bots: [(SpecialistAgent?, String)] = [(nil, "knock"), (wayfarer, "knock"), (ledger, "roundUps"), (sprout, "quiet")]
        var seed: UInt64 = 0x5EED_F00D
        func next(_ n: UInt64) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % n)
        }
        var rows: [[String: Any]] = []
        var count = 0
        for day in 5...7 {
            for minute in stride(from: day == 5 ? 6 * 60 : 0, to: 24 * 60, by: 20) {
                let now = at(day, minute / 60, minute % 60)
                let event: [String: Any] = ["day": day, "minute": minute, "kind": "tick", "autonomy": ""]
                if let r = roundUps.tick(now: now, calendar: calendar) {
                    rows.append(["event": event, "result": ["roundUp": r.kind.rawValue, "notes": r.notes.count, "pushed": r.pushed]])
                } else {
                    rows.append(["event": event, "result": ["roundUp": NSNull()]])
                }
                guard next(3) == 0 else { continue }
                let (bot, level) = bots[next(UInt64(bots.count))]
                count += 1
                let before = (pushes.count, roundUps.state.held.count)
                let item = try XCTUnwrap(try note("rec-\(count)", at: now.addingTimeInterval(60), from: bot))
                let outcome = pushes.count > before.0 ? "notify"
                    : roundUps.state.held.contains { $0.id == item.id } ? "held" : "kept"
                rows.append(["event": ["day": day, "minute": minute, "kind": "note", "autonomy": level],
                             "result": ["outcome": outcome]])
            }
        }
        XCTAssertGreaterThan(count, 40)
        let url: URL = {
            let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
            return env.isEmpty ? directory : URL(fileURLWithPath: env)
        }()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
        try data.write(to: url.appendingPathComponent("familiar_roundups.json"), options: .atomic)
    }

    func testAutonomyPersistsAndDecidesWhoKnocks() throws {
        try roundUps.setAutonomy(.roundUps, for: ledger.id.uuidString)
        try roundUps.setAutonomy(.quiet, for: sprout.id.uuidString)
        XCTAssertThrowsError(try roundUps.setAutonomy(.quiet, for: UUID().uuidString), "Unknown bots are refused")

        let reopened = makeRoundUps()
        XCTAssertEqual(reopened.autonomy(for: ledger.id.uuidString), .roundUps, "Autonomy survives a restart")
        XCTAssertEqual(reopened.autonomy(for: sprout.id.uuidString), .quiet)
        XCTAssertEqual(reopened.autonomy(for: FamiliarRoundUpPolicy.pipKey), .knock, "Pip knocks by default")
        roundUps = reopened

        try note("ledger", at: at(5, 10), from: ledger)
        try note("sprout", at: at(5, 10, 5), from: sprout)
        XCTAssertEqual(sent, 0, "Neither bot knocks")
        XCTAssertEqual(roundUps.state.held.map(\.botKey), [ledger.id.uuidString], "Only Ledger's note waits for the round-up")
        try note("pip", at: at(5, 10, 10))
        XCTAssertEqual(pushes.count, 1, "Pip still knocks")

        try roundUps.setAutonomy(.knock, for: ledger.id.uuidString)
        XCTAssertEqual(makeRoundUps().autonomy(for: ledger.id.uuidString), .knock, "Changing it back persists too")
    }
}
