import XCTest
@testable import Cantrip

final class ProcessRunnerInputXCTests: XCTestCase {
    /// Copies of several tabs at once: every shared worker thread waits for a command, and each command waits for its
    /// input. Whoever writes that input can't be waiting for one of those threads.
    func testCommandsGetTheirInputWhileEveryWorkerThreadWaitsForOne() async throws {
        let text = Data("one\ntwo\n".utf8), count = ProcessInfo.processInfo.activeProcessorCount * 2
        let results = await withTaskGroup(of: ProcessRunner.Result?.self) { group in
            for _ in 0..<count {
                group.addTask(priority: .utility) { try? ProcessRunner.run("/bin/cat", input: text, timeout: 8) }
            }
            return await group.reduce(into: [ProcessRunner.Result?]()) { $0.append($1) }
        }
        XCTAssertEqual(results.filter { $0?.timedOut != false }.count, 0, "commands of \(count) that never got their input")
        XCTAssertEqual(results.compactMap { $0?.output }.filter { $0 == text }.count, count)
    }

    /// More than a pipe holds, to a command that reads it late, and to one that never does.
    func testLongInputArrivesWholeAndAnIgnoredOneIsHarmless() throws {
        let long = Data(repeating: 65, count: 1_000_000)
        XCTAssertEqual(try ProcessRunner.run("/bin/sh", ["-c", "sleep 0.2; cat"], input: long, timeout: 20).output, long)
        XCTAssertTrue(try ProcessRunner.run("/usr/bin/true", input: long, timeout: 20).succeeded)
    }
}
