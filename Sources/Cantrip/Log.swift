import Foundation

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

    static func write(_ message: String) {
        queue.async {
            let line = "[\(df.string(from: Date()))] \(SecretRedaction.redact(message))\n"
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                let size = handle.seekToEndOfFile() + UInt64(data.count)
                handle.write(data)
                try? handle.close()
                if size > maximumBytes {
                    LogRotation.rotate(url, maximumBytes: maximumBytes, archives: archiveCount)
                }
            } else {
                try? data.write(to: url)
            }
        }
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
        let size = handle.seekToEndOfFile()
        guard size > bytes else {
            handle.seek(toFileOffset: 0)
            return handle.readDataToEndOfFile()
        }
        handle.seek(toFileOffset: size - bytes)
        let data = handle.readDataToEndOfFile()
        guard let newline = data.firstIndex(of: 0x0A) else { return data }
        return data.subdata(in: data.index(after: newline)..<data.endIndex)
    }
}
