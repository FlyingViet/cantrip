import XCTest
@testable import Cantrip

/// Design section 16, phase 2, item 8: what the agents' programs take on the main device, before and after tabs moved away.
@MainActor
final class ClusterMemoryXCTests: XCTestCase {
    private func samples(_ hours: ClosedRange<Double>, cli: Int, here: Int, away: Int, swap: Int = 0, now: Int) -> [AgentMemory.Sample] {
        stride(from: now - Int(hours.upperBound * 3_600), through: now - Int(hours.lowerBound * 3_600), by: AgentMemory.everySeconds)
            .map { .init(t: $0, cli: cli << 20, n: here, swap: swap, here: here, away: away) }
    }

    func testTheReportComparesTheSameWorkloadBeforeAndAfter() {
        let now = 1_800_000_000, before = samples(30...50, cli: 2_700, here: 3, away: 0, now: now)
        func report(_ last: [AgentMemory.Sample]) -> AgentMemory.Report { AgentMemory.report(before + last, now: now) }
        let moved = report(samples(0...24, cli: 240, here: 0, away: 3, now: now))
        XCTAssertEqual([moved.before, moved.now], [900 << 20, 80 << 20])
        XCTAssertEqual(moved.saved, 91)
        XCTAssertEqual(moved.holds, true)
        // Fewer busy tabs aren't a saving.
        let quiet = report(samples(0...24, cli: 900, here: 1, away: 0, now: now))
        XCTAssertEqual(quiet.saved, 0)
        XCTAssertNil(quiet.holds, "no tab worked elsewhere")
        // One of three elsewhere is a third, not the goal.
        let third = report(samples(0...24, cli: 1_800, here: 2, away: 1, now: now))
        XCTAssertEqual(third.saved, 33)
        XCTAssertEqual(third.holds, false)
        XCTAssertEqual(report(samples(0...24, cli: 240, here: 0, away: 3, swap: 1, now: now)).holds, false, "any swap")
        XCTAssertNil(report(samples(0...20, cli: 240, here: 0, away: 3, now: now)).holds, "not a whole day")
        XCTAssertNil(report(samples(16...24, cli: 240, here: 0, away: 3, now: now) + samples(0...8, cli: 240, here: 0, away: 3, now: now)).holds, "a gap doesn't count")
        XCTAssertNil(AgentMemory.report(samples(0...24, cli: 240, here: 0, away: 3, now: now), now: now).holds, "nothing to compare with")
        XCTAssertTrue(AgentMemory.describe(moved).contains("91 percent less"))
    }

    /// Only the agents' programs this app started count, by their memory and not by their number.
    func testItMeasuresTheAgentProgramsThisAppStarted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-memory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func start(_ name: String) throws -> Process {
            let link = folder.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/usr/bin/awk"))
            let p = Process()
            (p.executableURL, p.arguments) = (link, ["BEGIN { s = sprintf(\"%60000000s\", \"x\"); system(\"sleep 30\"); print length(s) }"])
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            return p
        }
        let before = AgentMemory.measure(under: getpid())
        let agent = try start("claude"), other = try start("editor")
        defer { for p in [agent, other] { p.terminate() } }
        var now = before
        for _ in 0..<100 where now.bytes - before.bytes < 50_000_000 {
            try await Task.sleep(for: .milliseconds(50)) // check:allow-timer: the program fills its memory
            now = AgentMemory.measure(under: getpid())
        }
        XCTAssertEqual(now.count - before.count, 1, "the other program isn't an agent's")
        XCTAssertGreaterThan(now.bytes - before.bytes, 50_000_000)
        XCTAssertLessThan(now.bytes - before.bytes, 180_000_000, "one of the two")
        XCTAssertEqual(AgentMemory.measure(under: other.processIdentifier).count, 0, "not started by that one")
        XCTAssertGreaterThanOrEqual(AgentMemory.swapUsed(), 0)
    }

    func testSamplesAreKeptForAMonthAndASingleDeviceMeasuresNothing() async throws {
        let file = AgentMemory.file
        AgentMemory.file = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-memory-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: AgentMemory.file); AgentMemory.file = file }
        ClusterSettings.refresh()
        XCTAssertFalse(AgentMemory.isMeasuring, "one device: no timer")
        XCTAssertTrue(AgentMemory.samples().isEmpty)
        let day = 86_400
        for t in [0, 1, 20, 29] { AgentMemory.append(.init(t: t * day, cli: 1, n: 1, swap: 0, here: 1, away: 0)) }
        XCTAssertEqual(AgentMemory.samples().map(\.t), [0, 1, 20, 29].map { $0 * day })
        AgentMemory.append(.init(t: 32 * day, cli: 1, n: 1, swap: 0, here: 1, away: 0))
        XCTAssertEqual(AgentMemory.samples().map(\.t), [20, 29, 32].map { $0 * day })
    }
}
