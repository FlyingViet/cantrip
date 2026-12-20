import Foundation
import os

/// Appends to a file with the throwing `FileHandle` calls only. The older ones
/// (`write(_:)`, `seekToEndOfFile()`, `readDataToEndOfFile()`) raise an Objective-C exception
/// when the write fails, which Swift can't catch: a full disk aborted the host that way.
enum FileAppend {
    /// Appends `data`, creating the file when it doesn't exist. Returns the file's size afterwards.
    @discardableResult
    static func append(_ data: Data, to url: URL) throws -> UInt64 {
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            // Only a missing file is created: a file that can't be opened right now (too many
            // open files, say) must not be replaced by this one line.
            guard !FileManager.default.fileExists(atPath: url.path) else { throw error }
            try data.write(to: url)
            return UInt64(data.count)
        }
        defer { try? handle.close() }
        return try append(data, to: handle)
    }

    @discardableResult
    static func append(_ data: Data, to handle: FileHandle) throws -> UInt64 {
        let end = try handle.seekToEnd()
        try handle.write(contentsOf: data)
        return end + UInt64(data.count)
    }

    /// The POSIX error under a Foundation one (ENOSPC under "the volume is out of space").
    static func posixCode(of error: Error) -> Int32? {
        var current: NSError? = error as NSError
        while let found = current {
            if found.domain == NSPOSIXErrorDomain { return Int32(found.code) }
            current = found.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    /// "No space left on device", or Foundation's wording when there is no POSIX error.
    static func describe(_ error: Error) -> String {
        if let code = posixCode(of: error) { return String(cString: strerror(code)) }
        return (error as NSError).localizedDescription
    }
}

/// One log file: appends lines, rotates past `maximumBytes`, and keeps going when a write fails.
/// A failed line is dropped and reported out of band, at most once per `reportInterval`; the
/// first line written afterwards says how many were dropped. Not thread-safe: `Log` calls it on
/// its queue.
final class LogWriter {
    static let reportInterval: TimeInterval = 60

    let url: URL
    let maximumBytes: UInt64
    let archiveCount: Int
    private let append: (Data, URL) throws -> UInt64
    private let report: (String) -> Void
    private let now: () -> Date

    /// Lines dropped since the last one that reached the file.
    private(set) var dropped = 0
    private var droppedSince: Date?
    private var lastReport: Date?
    private var lastProblem = ""

    init(url: URL, maximumBytes: UInt64 = Log.maximumBytes, archiveCount: Int = Log.archiveCount,
         append: @escaping (Data, URL) throws -> UInt64 = { try FileAppend.append($0, to: $1) },
         report: @escaping (String) -> Void = Log.reportOutOfBand,
         now: @escaping () -> Date = Date.init) {
        self.url = url
        self.maximumBytes = maximumBytes
        self.archiveCount = archiveCount
        self.append = append
        self.report = report
        self.now = now
    }

    /// False when the line could not be written (it is dropped, never retried).
    @discardableResult
    func write(_ line: Data) -> Bool {
        var data = line
        if dropped > 0, let since = droppedSince {
            let note = "[\(Log.clock(now()))] log: \(dropped) line\(dropped == 1 ? " was" : "s were") not written "
                + "since \(Log.clock(since)) (\(lastProblem))\n"
            data = Data(note.utf8) + line
        }
        do {
            let size = try append(data, url)
            if dropped > 0 {
                report("Cantrip's log is being written again (\(url.path)); \(dropped) line\(dropped == 1 ? "" : "s") were dropped.")
            }
            dropped = 0
            droppedSince = nil
            lastReport = nil
            if size > maximumBytes {
                LogRotation.rotate(url, maximumBytes: maximumBytes, archives: archiveCount)
            }
            return true
        } catch {
            let moment = now()
            dropped += 1
            droppedSince = droppedSince ?? moment
            lastProblem = FileAppend.describe(error)
            if lastReport.map({ moment.timeIntervalSince($0) >= Self.reportInterval }) ?? true {
                lastReport = moment
                report("Cantrip can't write its log (\(url.path)): \(lastProblem). "
                    + "\(dropped) line\(dropped == 1 ? "" : "s") dropped since \(Log.clock(droppedSince ?? moment)).")
            }
            return false
        }
    }
}

/// Dead-simple file logger: ~/Library/Logs/Cantrip.log, rotated past `maximumBytes` into
/// Cantrip.log.1 … .`archiveCount` (.1 is the newest).
enum Log {
    static let maximumBytes: UInt64 = 10 * 1024 * 1024
    static let archiveCount = 3

    private static let url: URL = {
        let env = ProcessInfo.processInfo.environment
        let isXCTest = (Bundle.main.bundleIdentifier == "com.apple.dt.xctest.tool"
            || env["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName == "xctest"
            || ProcessInfo.processInfo.processName == "swiftpm-testing-helper")
            && NSClassFromString("XCTestCase") != nil
        let base: URL
        if isXCTest {
            let parent = env["CFFIXED_USER_HOME"]
                .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.temporaryDirectory
            base = parent
                .appendingPathComponent("cantrip-xctest-home-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser
        }
        let dir = base.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Cantrip.log")
    }()
    static var fileURL: URL { url }
    private static let queue = DispatchQueue(label: "log")
    private static let df: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    private static let writer = LogWriter(url: url)
    private static let outOfBand = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.cantrip", category: "log")

    /// A log line's time of day. Only used on the log queue (and by tests on one thread).
    static func clock(_ date: Date) -> String { df.string(from: date) }

    static func write(_ message: String) {
        queue.async {
            let line = "[\(df.string(from: Date()))] \(SecretRedaction.redact(message))\n"
            guard let data = line.data(using: .utf8) else { return }
            writer.write(data)
        }
    }

    /// Where a log failure goes when the log itself can't take it: the unified log (Console,
    /// `log show`) and stderr. Never raises, whatever state stderr is in.
    static func reportOutOfBand(_ message: String) {
        outOfBand.error("\(message, privacy: .public)")
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    }

    /// Replaces each fragment in the log and its archives, byte for byte (deleted prompts).
    static func redact(_ fragments: [String], with replacement: String) {
        let wanted = fragments.filter { !$0.isEmpty }.map { Data($0.utf8) }
        guard !wanted.isEmpty else { return }
        let replacementData = Data(replacement.utf8)
        queue.async {
            for file in [url] + (1...archiveCount).map({ LogRotation.archive(of: url, $0) }) {
                guard var data = try? Data(contentsOf: file) else { continue }
                var changed = false
                for fragment in wanted {
                    var start = data.startIndex
                    while let found = data.range(of: fragment, in: start..<data.endIndex) {
                        data.replaceSubrange(found, with: replacementData)
                        start = found.lowerBound + replacementData.count
                        changed = true
                    }
                }
                if changed { try? data.write(to: file, options: .atomic) }
            }
        }
    }

    /// Waits for queued lines, for code paths that exit immediately.
    static func flush() {
        queue.sync {}
    }
}

enum LogRotation {
    static func archive(of url: URL, _ number: Int) -> URL {
        URL(fileURLWithPath: url.path + ".\(number)")
    }

    /// Moves the log to `.1`, shifting older archives up and dropping the oldest. A log far over
    /// the limit (written before rotation existed) keeps only its newest `maximumBytes`.
    static func rotate(_ url: URL, maximumBytes: UInt64, archives: Int) {
        let files = FileManager.default
        guard archives > 0 else {
            try? files.removeItem(at: url)
            return
        }
        try? files.removeItem(at: archive(of: url, archives))
        for number in stride(from: archives - 1, through: 1, by: -1)
        where files.fileExists(atPath: archive(of: url, number).path) {
            try? files.moveItem(at: archive(of: url, number), to: archive(of: url, number + 1))
        }
        let size = (try? files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
        if size > maximumBytes * 2, let tail = tail(of: url, bytes: maximumBytes) {
            try? tail.write(to: archive(of: url, 1), options: .atomic)
            try? files.removeItem(at: url)
        } else {
            try? files.moveItem(at: url, to: archive(of: url, 1))
        }
    }

    /// The file's last `bytes`, starting at a line boundary.
    static func tail(of url: URL, bytes: UInt64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > bytes ? size - bytes : 0
        guard (try? handle.seek(toOffset: start)) != nil, let read = try? handle.readToEnd() else {
            return size == start ? Data() : nil
        }
        guard start > 0 else { return read }
        guard let newline = read.firstIndex(of: 0x0A) else { return read }
        return read.subdata(in: read.index(after: newline)..<read.endIndex)
    }
}
