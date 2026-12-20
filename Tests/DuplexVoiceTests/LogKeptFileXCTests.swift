import XCTest
@testable import Cantrip

/// The log keeps one descriptor open instead of opening, seeking and closing the file for every
/// line. What reaches the file must be exactly what the open-per-line path wrote, and a line must
/// never land in a file that is no longer the log (rotated, rewritten or deleted).
final class LogKeptFileXCTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("log-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func line(_ index: Int) -> Data { Data("[00:00:00.000] line \(index) of the log\n".utf8) }
    private func text(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

    /// DIFFERENTIAL: the kept descriptor against `FileAppend.append(_:to:)`, line by line.
    func testKeptFileWritesWhatOpenPerLineWroteWithOneOpen() throws {
        let kept = root.appendingPathComponent("kept.log")
        let reference = root.appendingPathComponent("reference.log")
        try Data("already here\n".utf8).write(to: kept)
        try Data("already here\n".utf8).write(to: reference)
        let file = KeptLogFile()
        for index in 0..<500 {
            XCTAssertEqual(try file.append(line(index), to: kept), try FileAppend.append(line(index), to: reference),
                           "size after line \(index)")
        }
        XCTAssertEqual(try Data(contentsOf: kept), try Data(contentsOf: reference))
        XCTAssertTrue(try text(kept).hasPrefix("already here\n"), "opening never empties the file")
        XCTAssertEqual(file.opens, 1, "500 lines through one descriptor")
    }

    func testALineNeverLandsInAFileThatIsNoLongerTheLog() throws {
        let log = root.appendingPathComponent("Cantrip.log")
        let archive = root.appendingPathComponent("Cantrip.log.1")
        let file = KeptLogFile()
        try file.append(line(1), to: log)

        // Rotated away: the next line starts a new file at the path.
        try FileManager.default.moveItem(at: log, to: archive)
        XCTAssertEqual(try file.append(line(2), to: log), UInt64(line(2).count))
        XCTAssertEqual(try text(archive), String(decoding: line(1), as: UTF8.self))
        XCTAssertEqual(try text(log), String(decoding: line(2), as: UTF8.self))

        // Rewritten in place (deleted prompts are replaced this way): a new file under the same name.
        try Data("rewritten\n".utf8).write(to: log, options: .atomic)
        try file.append(line(3), to: log)
        XCTAssertEqual(try text(log), "rewritten\n" + String(decoding: line(3), as: UTF8.self))

        // Deleted: created again.
        try FileManager.default.removeItem(at: log)
        try file.append(line(4), to: log)
        XCTAssertEqual(try text(log), String(decoding: line(4), as: UTF8.self))
        XCTAssertEqual(file.opens, 4)
    }

    func testAPathThatCannotBeOpenedThrowsAndIsLeftAsItIs() throws {
        let folder = root.appendingPathComponent("a-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try KeptLogFile().append(line(1), to: folder)) { error in
            XCTAssertEqual(FileAppend.posixCode(of: error), EISDIR, "\(error)")
        }

        let locked = root.appendingPathComponent("locked.log")
        try Data("keep me\n".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: locked.path)
        XCTAssertThrowsError(try KeptLogFile().append(line(1), to: locked)) { error in
            XCTAssertEqual(FileAppend.posixCode(of: error), EACCES, "\(error)")
            XCTAssertEqual(FileAppend.describe(error), "Permission denied")
        }
        XCTAssertEqual(try text(locked), "keep me\n", "a log that can't be opened is never replaced")

        XCTAssertThrowsError(try KeptLogFile().append(line(1), to: root.appendingPathComponent("missing/dir.log")))
    }

    /// Two writers on one log, as the window app and the background engine are.
    func testTwoWritersNeverOverwriteEachOther() throws {
        let log = root.appendingPathComponent("shared.log")
        let first = KeptLogFile()
        let second = KeptLogFile()
        for index in 0..<200 {
            try first.append(Data("A\(index)\n".utf8), to: log)
            try second.append(Data("B\(index)\n".utf8), to: log)
        }
        let lines = try text(log).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 400)
        XCTAssertEqual(lines.filter { $0.hasPrefix("A") }, (0..<200).map { "A\($0)" })
        XCTAssertEqual(lines.filter { $0.hasPrefix("B") }, (0..<200).map { "B\($0)" })
    }

    /// The real writer: every line survives rotation, in order, across the log and its archives.
    func testWriterKeepsEveryLineAcrossRotations() throws {
        let log = root.appendingPathComponent("Cantrip.log")
        let writer = LogWriter(url: log, maximumBytes: 2_000, archiveCount: 3, report: { _ in })
        for index in 0..<150 { XCTAssertTrue(writer.write(line(index))) }
        let files = [3, 2, 1].map { LogRotation.archive(of: log, $0) } + [log]
        let lines = try files.filter { FileManager.default.fileExists(atPath: $0.path) }
            .flatMap { try text($0).split(separator: "\n").map(String.init) }
        let all = (0..<150).map { "[00:00:00.000] line \($0) of the log" }
        XCTAssertEqual(lines, Array(all.suffix(lines.count)), "the newest lines, in order, none twice")
        XCTAssertGreaterThan(lines.count, 100)
        let opens = try XCTUnwrap(writer.file).opens
        XCTAssertGreaterThan(opens, 1, "the log was rotated")
        XCTAssertLessThan(opens, 12, "one open per rotation, not per line: \(opens)")
    }

    func testPerLineCost() throws {
        let count = 20_000
        let kept = root.appendingPathComponent("timing-kept.log")
        let reference = root.appendingPathComponent("timing-reference.log")
        var start = CFAbsoluteTimeGetCurrent()
        for index in 0..<count { try FileAppend.append(line(index), to: reference) }
        let openPerLine = CFAbsoluteTimeGetCurrent() - start
        let file = KeptLogFile()
        start = CFAbsoluteTimeGetCurrent()
        for index in 0..<count { try file.append(line(index), to: kept) }
        let keptOpen = CFAbsoluteTimeGetCurrent() - start
        print(String(format: "LOG-TIMING %d lines: open per line %.1f µs/line, kept descriptor %.1f µs/line",
                     count, openPerLine / Double(count) * 1e6, keptOpen / Double(count) * 1e6))
        XCTAssertEqual(try Data(contentsOf: kept), try Data(contentsOf: reference))
    }
}
