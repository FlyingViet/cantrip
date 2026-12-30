import XCTest
@testable import Cantrip

/// The daily cleanup removes test runs' leftovers from the user's temporary folder: only `tmp.*` and
/// `cantrip-verify-home-*` folders, idle for a day and not open. Each kept case is one condition away
/// from a removed one, so dropping a condition fails here.
final class TemporaryFolderSweepXCTests: XCTestCase {
    private var root: URL!
    private var folder: URL { root.appendingPathComponent("T") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("temporary-folder-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? StorageUpkeep.removeTree(root) }

    @discardableResult
    private func make(_ name: String, file: String? = "Library/Caches/a.bin") throws -> URL {
        let made = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        if let file {
            let url = made.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 9_000).write(to: url)
        }
        return made
    }

    /// The real cleanup, `hours` after the fixtures were made.
    private func sweep(after hours: Double = 25, dryRun: Bool = false, protected: [String] = [],
                       open: (() -> [String]?)? = nil) throws -> (left: [String], report: StorageUpkeep.Report, lines: [String]) {
        let none = root.appendingPathComponent("none")
        var configuration = StorageUpkeep.Configuration(
            sessionRoot: none, outputFolders: none.appendingPathComponent("folders.json"), memoryVault: nil, repositoryParents: [],
            worktreeSearchRoots: [], agentRoots: [], stateDirectory: root.appendingPathComponent("state"), sessionRetention: 86_400)
        configuration.protectedPaths = protected
        configuration.now = Date().addingTimeInterval(hours * 3_600)
        configuration.temporaryFolder = folder
        if let open { configuration.openPaths = open }
        var lines: [String] = []
        let report = try XCTUnwrap(StorageUpkeep.perform(configuration, dryRun: dryRun) { lines.append($0) })
        return (try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), report, lines)
    }

    /// For the verification gate. In a file: a printed line can be missing from a long run's log.
    private func record(kept: Int, of open: Int, as name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["kept": kept, "open": open], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func testOnlyTheTwoKindsGoAfterADay() throws {
        try make("tmp.AbCdEfGh12")
        try make("tmp.Empty00000", file: nil)
        try make("cantrip-verify-home-x1y2")
        try make("com.example.app")
        try make("tmpfolder")
        try Data().write(to: folder.appendingPathComponent("tmp.aFile00000"))
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("tmp.aLink00000"), withDestinationURL: elsewhere)
        XCTAssertEqual(try sweep(after: 23).left.count, 7, "nothing is a day old yet")

        let dry = try sweep(dryRun: true)
        XCTAssertEqual(dry.left.count, 7, "a dry run removes nothing")
        XCTAssertEqual(dry.lines.count, 3)
        XCTAssertTrue(dry.lines.allSatisfy { $0.hasPrefix("temporary folder would remove: ") && $0.hasSuffix(" h, not open)") }, "\(dry.lines)")
        XCTAssertTrue(dry.report.summary.hasPrefix("Would remove 3 temporary folders ("), dry.report.summary)
        dry.lines.forEach { print("dry run: \($0.replacingOccurrences(of: StorageUpkeep.resolved(folder.path), with: "$TMPDIR"))") }

        let real = try sweep()
        XCTAssertEqual(real.left, ["com.example.app", "tmp.aFile00000", "tmp.aLink00000", "tmpfolder"])
        XCTAssertGreaterThan(real.report.bytesByCategory?["temporaryFolders"] ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.path))
    }

    func testAChangeAnywhereInsideKeepsIt() throws {
        // In folders the worktree sweep skips, and deep down.
        for (name, file) in [("tmp.git0000000", ".git/index"), ("tmp.build00000", "build/a.o"), ("tmp.deep000000", "a/b/c/d")] {
            let made = try make(name, file: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(20 * 3_600)],
                                                  ofItemAtPath: made.appendingPathComponent(file).path)
        }
        // Copied with its old date: when it arrived counts.
        let copied = try make("tmp.copied0000")
        for path in ["Library/Caches/a.bin", "Library/Caches", "Library", ""] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)],
                                                  ofItemAtPath: copied.appendingPathComponent(path).path)
        }
        XCTAssertEqual(try sweep(after: 23).left.count, 4)
        XCTAssertEqual(try sweep(after: 25).left, ["tmp.build00000", "tmp.deep000000", "tmp.git0000000"])
    }

    func testAnOpenFolderStays() throws {
        let file = try make("tmp.openfile00").appendingPathComponent("Library/Caches/a.bin")
        let here = try make("tmp.workingdir")
        try make("tmp.closed0000")
        let handle = try FileHandle(forReadingFrom: file)
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        sleeper.currentDirectoryURL = here
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        XCTAssertEqual(try sweep(open: { nil }).left.count, 3, "when open files can't be listed, nothing goes")
        let kept = try sweep().left
        XCTAssertEqual(kept, ["tmp.openfile00", "tmp.workingdir"])
        try record(kept: kept.count, of: 2, as: "temporary_folder_sweep.json")
        try handle.close()
        sleeper.terminate()
        sleeper.waitUntilExit()
        XCTAssertEqual(try sweep().left, [])
    }

    /// The gate's negative control: a cleanup that isn't told what is open takes the open folder.
    func testWithoutAskingWhatIsOpenAnOpenFolderGoes() throws {
        let file = try make("tmp.openfile00").appendingPathComponent("Library/Caches/a.bin")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let kept = try sweep(open: { [] }).left
        XCTAssertEqual(kept, [])
        try record(kept: kept.count, of: 1, as: "temporary_folder_sweep_blind.json")
    }

    func testAnOpenTabsFolderAndAnUnreadableOneStay() throws {
        let tab = try make("tmp.tab0000000", file: "work/a.txt")
        let closed = try make("tmp.unreadable")
        let inner = closed.appendingPathComponent("Library")
        chmod(inner.path, 0)
        defer { chmod(inner.path, 0o700) }
        let work = tab.appendingPathComponent("work").path
        XCTAssertEqual(try sweep(protected: [work]).left, ["tmp.tab0000000", "tmp.unreadable"])
        chmod(inner.path, 0o500)  // read-only, as Go's module cache is: it goes
        XCTAssertEqual(try sweep(protected: [work]).left, ["tmp.tab0000000"])
    }
}
