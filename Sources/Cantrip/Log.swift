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

/// Appends to one file through a descriptor that stays open between lines.
///
/// The descriptor is opened with `O_APPEND`, so the kernel puts every write at the end of the
/// file, also when another Cantrip process writes the same log, and with `O_CREAT` without
/// `O_TRUNC`, so opening can create the file but never empty it. Before each line one `stat`
/// checks that the path still names the file the descriptor has: after a rotation, a rewrite
/// (`Log.redact`) or someone deleting the log, the path is opened again. Only POSIX calls,
/// which report a failure as `errno`: nothing here can raise an exception.
///
/// Not thread-safe: `LogWriter` uses it on the log queue.
final class KeptLogFile {
    private var descriptor: Int32 = -1
    private var device: dev_t = 0
    private var inode: ino_t = 0
    /// Times the path was opened: once, plus once for every time the file was replaced.
    private(set) var opens = 0

    deinit { closeDescriptor() }

    /// Appends `data` to the file at `url`, creating it when it doesn't exist. Returns the
    /// file's size afterwards.
    @discardableResult
    func append(_ data: Data, to url: URL) throws -> UInt64 {
        var onDisk = stat()
        let found = stat(url.path, &onDisk) == 0
        if descriptor < 0 || !found || onDisk.st_dev != device || onDisk.st_ino != inode {
            onDisk = try open(url)
        }
        try write(data)
        return UInt64(max(0, onDisk.st_size)) + UInt64(data.count)
    }

    private func open(_ url: URL) throws -> stat {
        closeDescriptor()
        let opened = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard opened >= 0 else { throw Self.failure(errno) }
        var info = stat()
        guard fstat(opened, &info) == 0 else {
            let code = errno
            Darwin.close(opened)
            throw Self.failure(code)
        }
        descriptor = opened
        device = info.st_dev
        inode = info.st_ino
        opens += 1
        return info
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Self.failure(errno)
                }
                offset += written
            }
        }
    }

    private func closeDescriptor() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    private static func failure(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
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
    /// The open file lines go to, unless `append` was given: a line is a `stat` and a `write`,
    /// not an open, a seek, a write and a close.
    let file: KeptLogFile?
    private let append: (Data, URL) throws -> UInt64
    private let report: (String) -> Void
    private let now: () -> Date

    /// Lines dropped since the last one that reached the file.
    private(set) var dropped = 0
    private var droppedSince: Date?
    private var lastReport: Date?
    private var lastProblem = ""

    init(url: URL, maximumBytes: UInt64 = Log.maximumBytes, archiveCount: Int = Log.archiveCount,
         append: ((Data, URL) throws -> UInt64)? = nil,
         report: @escaping (String) -> Void = Log.reportOutOfBand,
         now: @escaping () -> Date = Date.init) {
        self.url = url
        self.maximumBytes = maximumBytes
        self.archiveCount = archiveCount
        let kept = append == nil ? KeptLogFile() : nil
        self.file = kept
        self.append = append ?? { data, url in try kept!.append(data, to: url) }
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
