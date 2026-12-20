import XCTest
@testable import Cantrip

/// A log write that fails must never take the host down. The older `FileHandle` calls raise an
/// Objective-C exception on a failed write (a full disk aborted the engine that way); these
/// tests fail the write for real (a closed descriptor, a read-only handle, a full volume) and
/// check that it comes back as an error, is reported once, and that logging resumes.
final class LogWriteFailureXCTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("log-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private static let outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let url = env.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-verify-traces-\(getpid())")
            : URL(fileURLWithPath: env)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func line(_ text: String) -> Data { Data("[00:00:00.000] \(text)\n".utf8) }

    // MARK: - Handles that fail

    func testAppendToAClosedDescriptorThrowsInsteadOfRaising() throws {
        let file = root.appendingPathComponent("closed.log")
        try Data("first\n".utf8).write(to: file)
        let descriptor = open(file.path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        close(descriptor)

        XCTAssertThrowsError(try FileAppend.append(line("after close"), to: handle)) { error in
            XCTAssertEqual(FileAppend.posixCode(of: error), EBADF, "\(error)")
            XCTAssertEqual(FileAppend.describe(error), "Bad file descriptor")
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\n")
    }

    func testAppendToAReadOnlyHandleThrows() throws {
        let file = root.appendingPathComponent("read-only.log")
        try Data("first\n".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        XCTAssertThrowsError(try FileAppend.append(line("read only"), to: handle)) { error in
            XCTAssertEqual(FileAppend.posixCode(of: error), EBADF, "\(error)")
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\n")
    }

    func testAppendCreatesAMissingFileAndNeverReplacesOneItCannotOpen() throws {
        let file = root.appendingPathComponent("new.log")
        XCTAssertEqual(try FileAppend.append(Data("one\n".utf8), to: file), 4)
        XCTAssertEqual(try FileAppend.append(Data("two\n".utf8), to: file), 8)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one\ntwo\n")

        // A folder where the log should be: an error, and the folder is still there.
        let folder = root.appendingPathComponent("folder.log")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FileAppend.append(line("into a folder"), to: folder))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue)

        // A log this process can't open keeps its lines: it is not replaced by the new one.
        try XCTSkipIf(getuid() == 0, "root opens the file anyway")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertThrowsError(try FileAppend.append(line("no permission"), to: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "one\ntwo\n")
    }

    // MARK: - The writer

    /// Drives the real `LogWriter` through the ledger fixture's writes (the disk fills, then has
    /// room again) and records what it did for the gate's replay check.
    func testRecordLogWriterThroughAFullDisk() throws {
        let fixtureURL = Self.repoRoot.appendingPathComponent("Verification/fixtures/traces/log_write_enospc.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
        let script = try XCTUnwrap(fixture["writes"] as? [String])
        let code = Int32(try XCTUnwrap(fixture["errno"] as? Int))

        let file = root.appendingPathComponent("Cantrip.log")
        var step = 0
        var reports: [String] = []
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = LogWriter(
            url: file,
            append: { data, url in
                // Foundation reports ENOSPC as a Cocoa error with the POSIX one underneath.
                guard script[step] == "ok" else {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [
                        NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
                    ])
                }
                return try FileAppend.append(data, to: url)
            },
            report: { reports.append($0) },
            now: { clock })

        var outcomes: [String] = []
        for index in script.indices {
            step = index
            outcomes.append(writer.write(line("line \(index + 1)")) ? "written" : "dropped")
            clock += 1
        }
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        let note = lines.first { $0.contains("] log: ") } ?? ""
        let failures = script.filter { $0 != "ok" }.count
        XCTAssertEqual(outcomes, script.map { $0 == "ok" ? "written" : "dropped" })
        XCTAssertTrue(note.contains("\(failures) lines were not written"), note)
        XCTAssertTrue(note.contains("No space left on device"), note)
        XCTAssertEqual(lines.filter { $0.hasSuffix("] line 1") || $0.hasSuffix("] line \(script.count)") }.count, 2, text)
        XCTAssertEqual(writer.dropped, 0)
        // One report while it fails (the rest are inside the rate limit) and one when it recovers.
        XCTAssertEqual(reports.count, 2, "\(reports)")
        XCTAssertTrue(reports[0].contains("No space left on device") && reports[0].contains(file.path), reports[0])

        let recording: [String: Any] = [
            "outcomes": outcomes,
            "process": "running",
            "failure_reports": reports.filter { $0.contains("can't write") }.count,
            "problem": String(cString: strerror(code)),
            "note_lines_dropped": failures,
            "note_written": !note.isEmpty,
            "closed_descriptor_threw": (try? FileAppend.append(line("x"), to: closedHandle())) == nil,
        ]
        let data = try JSONSerialization.data(withJSONObject: recording, options: [.sortedKeys])
        try data.write(to: Self.outputDirectory.appendingPathComponent("log_write_failures.json"), options: .atomic)
    }

    private func closedHandle() throws -> FileHandle {
        let file = root.appendingPathComponent("closed-\(UUID().uuidString).log")
        try Data().write(to: file)
        let descriptor = open(file.path, O_WRONLY)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        close(descriptor)
        return handle
    }

    func testFailureReportsAreRateLimited() throws {
        var reports: [String] = []
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = LogWriter(url: root.appendingPathComponent("never.log"),
                               append: { _, _ in throw POSIXError(.ENOSPC) },
                               report: { reports.append($0) }, now: { clock })
        for _ in 0..<500 { XCTAssertFalse(writer.write(line("dropped"))) }
        XCTAssertEqual(reports.count, 1)
        clock += LogWriter.reportInterval - 1
        XCTAssertFalse(writer.write(line("dropped")))
        XCTAssertEqual(reports.count, 1)
        clock += 1
        XCTAssertFalse(writer.write(line("dropped")))
        XCTAssertEqual(reports.count, 2)
        XCTAssertTrue(reports[1].contains("502 lines dropped"), reports[1])
        XCTAssertEqual(writer.dropped, 502)
    }

    func testReportingNeverRaises() {
        // The real sink: the unified log and stderr, whatever state stderr is in.
        Log.reportOutOfBand("LogWriteFailureXCTests: a log failure report (expected in test output)")
    }

    // MARK: - A volume with no room left

    /// The incident itself: the log's volume is full. A 4 MB disk image is filled to the last
    /// block, then the real writer (real `FileAppend`, nothing injected) logs to it.
    func testWriterSurvivesAFullVolumeAndResumes() throws {
        let image = root.appendingPathComponent("full.dmg")
        let mount = root.appendingPathComponent("volume")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        func hdiutil(_ arguments: [String]) -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do { try process.run() } catch { return (-1, "\(error)") }
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let created = hdiutil(["create", "-size", "4m", "-fs", "HFS+", "-volname", "CantripLogFull", "-quiet", image.path])
        try XCTSkipIf(created.status != 0, "hdiutil can't create a disk image here: \(created.output)")
        let attached = hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", mount.path, "-quiet"])
        try XCTSkipIf(attached.status != 0, "hdiutil can't attach a disk image here: \(attached.output)")
        defer { _ = hdiutil(["detach", mount.path, "-force", "-quiet"]) }

        let file = mount.appendingPathComponent("Cantrip.log")
        var reports: [String] = []
        let writer = LogWriter(url: file, report: { reports.append($0) })
        XCTAssertTrue(writer.write(line("before the volume fills")))

        // Fill the volume: big blocks first, then single bytes until nothing fits.
        let filler = mount.appendingPathComponent("filler.bin")
        try Data().write(to: filler)
        let fill = try FileHandle(forWritingTo: filler)
        for size in [1 << 16, 1 << 9, 1] {
            let block = Data(repeating: 0x41, count: size)
            while (try? fill.write(contentsOf: block)) != nil {}
        }
        try? fill.close()

        // Pad the log's own last block, so the next line needs a block the volume doesn't have.
        for size in [64, 1] {
            var padded = 0
            while (try? FileAppend.append(Data(repeating: 0x2E, count: size), to: file)) != nil, padded < 8192 { padded += 1 }
        }

        var droppedLines = 0
        for index in 0..<20 where !writer.write(line("while the volume is full \(index)")) { droppedLines += 1 }
        XCTAssertEqual(droppedLines, 20, "every line is dropped while the volume is full")
        XCTAssertEqual(writer.dropped, 20)
        XCTAssertEqual(reports.count, 1, "one report, not one per line: \(reports)")
        XCTAssertTrue(reports.first?.contains("No space left on device") == true, "\(reports)")

        // Room again: the next line is written, after a note that says what was lost.
        try FileManager.default.removeItem(at: filler)
        XCTAssertTrue(writer.write(line("after room was made")))
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertTrue(text.contains("log: 20 lines were not written since"), String(text.suffix(300)))
        XCTAssertTrue(text.contains("(No space left on device)"))
        XCTAssertTrue(text.hasSuffix("] after room was made\n"))
        print("LogWriteFailureXCTests full volume: \(reports[0])")
        let tail = text.split(separator: "\n").suffix(2).map { $0.drop(while: { $0 == "." }) }
        print("LogWriteFailureXCTests full volume: \(tail.joined(separator: " | "))")
    }

    // MARK: - Rotation reads

    func testRotationTailReadsWithThrowingCalls() throws {
        let file = root.appendingPathComponent("tail.log")
        try Data("aaaa\nbbbb\ncccc\n".utf8).write(to: file)
        XCTAssertEqual(LogRotation.tail(of: file, bytes: 100), Data("aaaa\nbbbb\ncccc\n".utf8))
        XCTAssertEqual(LogRotation.tail(of: file, bytes: 7), Data("cccc\n".utf8))
        try Data().write(to: file)
        XCTAssertEqual(LogRotation.tail(of: file, bytes: 7), Data())
        XCTAssertNil(LogRotation.tail(of: root.appendingPathComponent("missing.log"), bytes: 7))
    }
}
