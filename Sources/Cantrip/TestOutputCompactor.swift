import Darwin
import Foundation

// MARK: - Test Runner Detection & Compaction Models

enum TestRunnerKind: String, Codable, CaseIterable, Sendable {
    case auto
    case swift
    case vitest
    case jest
    case pytest
    case cargo
    case go
    case generic
}

struct CompactedTestOutput: Codable, Equatable, Sendable {
    let runner: String
    let passed: Bool
    let exitCode: Int32
    let passedCount: Int?
    let failedCount: Int?
    let skippedCount: Int?
    let durationMS: Int?
    let summaryLine: String
    let compactedText: String
    let rawLogPath: String?
    let rawBytes: Int
    let compactedBytes: Int
}

// MARK: - Deterministic Failure-Only Test Output Compactor

/// Collapses verbose passing test chatter into a single concise pass/fail/duration summary line
/// while preserving full failing test names, assertions, compiler diagnostics, and stack traces.
/// Always persists the complete unmodified raw output to a `0600` artifact file on demand.
enum TestOutputCompactor {
    static let maxFailureBodyChars = 6_000
    /// Short retention (24h) for redacted raw test artifacts.
    static let maxArtifactAgeSeconds: TimeInterval = 24 * 60 * 60

    private static let secretRedactionRegexes: [NSRegularExpression] = [
        #"gh[pousr]_[A-Za-z0-9_]{16,}"#,
        #"github_pat_[A-Za-z0-9_]{20,}"#,
        #"sk-(?:proj-|ant-)?[A-Za-z0-9_-]{16,}"#,
        #"AKIA[0-9A-Z]{16}"#,
        #"Bearer\s+[A-Za-z0-9._~+/=-]{16,}"#,
        #"(?i)(?:api[_-]?key|secret|token|password|passwd|bw_session)\s*[:=]\s*['\"]?[A-Za-z0-9._~+/=-]{8,}['\"]?"#,
        #"-----BEGIN [A-Z ]+ PRIVATE KEY-----[\s\S]*?-----END [A-Z ]+ PRIVATE KEY-----"#
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Redacts credential/token patterns before persisting any raw test output to disk.
    static func redactSecrets(_ text: String) -> String {
        var out = text
        for rx in secretRedactionRegexes {
            let range = NSRange(out.startIndex..., in: out)
            out = rx.stringByReplacingMatches(in: out, range: range, withTemplate: "[REDACTED]")
        }
        return out
    }

    /// Detects the test runner from command text and/or output signatures.
    static func detectRunner(command: String?, output: String, hint: TestRunnerKind = .auto) -> TestRunnerKind {
        if hint != .auto { return hint }
        let cmd = (command ?? "").lowercased()
        if cmd.contains("swift test") || cmd.contains("xcodebuild") && cmd.contains("test")
            || output.contains("Test Suite '") || output.contains("Test Case '-[") || output.contains("✔ Test run with") {
            return .swift
        }
        if cmd.contains("vitest") || output.contains("Test Files") && (output.contains("RUN  v") || output.contains("vitest")) {
            return .vitest
        }
        if cmd.contains("jest") || output.contains("Test Suites:") && output.contains("Snapshots:") {
            return .jest
        }
        if cmd.contains("pytest") || cmd.contains("unittest")
            || output.contains("==== FAILURES ====") || output.contains("short test summary info")
            || output.range(of: #"Ran \d+ tests? in [0-9.]+s"#, options: .regularExpression) != nil {
            return .pytest
        }
        if cmd.contains("cargo test") || output.contains("test result: ok.") || output.contains("test result: FAILED.") {
            return .cargo
        }
        if cmd.contains("go test") || output.contains("--- PASS:") || output.contains("--- FAIL:")
            || output.range(of: #"(?m)^(ok|FAIL)\t\S+"#, options: .regularExpression) != nil {
            return .go
        }
        return .generic
    }

    /// Returns `true` if `command` invokes a recognized test runner (for tool/hook boundary compaction).
    static func isTestRunnerCommand(_ command: String) -> Bool {
        let lower = command.lowercased()
        let markers = [
            "swift test", "xcodebuild test", "vitest", "jest", "pytest",
            "unittest", "cargo test", "go test", "npm test", "pnpm test", "make test"
        ]
        return markers.contains { lower.contains($0) }
    }

    /// Compacts `output` for a test run:
    /// - Writes full unmodified `output` to a `0600` (`O_CREAT|O_EXCL|O_NOFOLLOW`) temp artifact file.
    /// - On pass (`exitCode == 0`): emits a concise single-line summary + raw log reference.
    /// - On failure (`exitCode != 0`): emits summary + filtered failure blocks (failing test names,
    ///   assertions, compiler errors, stack traces) with passing chatter stripped + raw log reference.
    static func compact(
        output: String,
        command: String? = nil,
        exitCode: Int32,
        durationMS: Int? = nil,
        runnerHint: TestRunnerKind = .auto,
        saveRawLog: Bool = true,
        logDirOverride: URL? = nil
    ) -> CompactedTestOutput {
        let runner = detectRunner(command: command, output: output, hint: runnerHint)
        let passed = (exitCode == 0)
        // Always redact credential/token patterns BEFORE extracting diagnostics OR writing raw logs.
        let safeOutput = redactSecrets(output)
        let rawLogPath = saveRawLog ? writeRawLog(safeOutput, runner: runner, dirOverride: logDirOverride) : nil
        let stats = extractStats(output: safeOutput, runner: runner, passed: passed)
        let resolvedDuration = durationMS ?? stats.durationMS
        let summaryLine = formatSummaryLine(
            runner: runner,
            passed: passed,
            exitCode: exitCode,
            passedCount: stats.passedCount,
            failedCount: stats.failedCount,
            skippedCount: stats.skippedCount,
            durationMS: resolvedDuration,
            rawLogPath: rawLogPath
        )

        let compactedText: String
        if passed {
            compactedText = summaryLine
        } else {
            let failureDetail = extractFailureDetails(output: safeOutput, runner: runner)
            if failureDetail.isEmpty {
                compactedText = summaryLine
            } else {
                let bounded = failureDetail.count > maxFailureBodyChars
                    ? String(failureDetail.prefix(maxFailureBodyChars)) + "\n… [truncated; see full raw log]"
                    : failureDetail
                compactedText = summaryLine + "\n\n" + bounded
            }
        }

        return CompactedTestOutput(
            runner: runner.rawValue,
            passed: passed,
            exitCode: exitCode,
            passedCount: stats.passedCount,
            failedCount: stats.failedCount,
            skippedCount: stats.skippedCount,
            durationMS: resolvedDuration,
            summaryLine: summaryLine,
            compactedText: compactedText,
            rawLogPath: rawLogPath,
            rawBytes: output.utf8.count,
            compactedBytes: compactedText.utf8.count
        )
    }

    /// Tool/hook boundary helper: compacts only when the command invokes a recognized test runner
    /// and the output is verbose (> 600 chars), preserving full error traces on failure.
    static func compactToolOutputIfTestRunner(
        command: String,
        output: String,
        exitCode: Int32,
        durationMS: Int? = nil,
        logDirOverride: URL? = nil
    ) -> CompactedTestOutput? {
        guard isTestRunnerCommand(command), output.count > 600 else { return nil }
        return compact(
            output: output,
            command: command,
            exitCode: exitCode,
            durationMS: durationMS,
            saveRawLog: true,
            logDirOverride: logDirOverride
        )
    }

    // MARK: - Runner-Specific Stat Extraction

    private struct ParsedStats {
        var passedCount: Int?
        var failedCount: Int?
        var skippedCount: Int?
        var durationMS: Int?
    }

    private static func extractStats(output: String, runner: TestRunnerKind, passed: Bool) -> ParsedStats {
        var stats = ParsedStats()
        switch runner {
        case .swift:
            // XCTest: "Executed 18 tests, with 2 failures (0 unexpected) in 2.150 (2.153) seconds"
            // or "Executed 3 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.427"
            let rx = try! NSRegularExpression(
                pattern: #"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures? .*? in ([0-9.]+)"#
            )
            let matches = rx.matches(in: output, range: NSRange(output.startIndex..., in: output))
            if let last = matches.last {
                let total = intGroup(output, last, 1) ?? 0
                let skipped = intGroup(output, last, 2) ?? 0
                let failed = intGroup(output, last, 3) ?? 0
                stats.failedCount = failed
                stats.skippedCount = skipped > 0 ? skipped : nil
                stats.passedCount = max(0, total - failed - skipped)
                if let secs = doubleGroup(output, last, 4) {
                    stats.durationMS = max(1, Int((secs * 1000).rounded()))
                }
            } else {
                // Swift Testing: "✔ Test run with 12 tests in 2 suites passed after 0.312 seconds."
                let stRx = try! NSRegularExpression(pattern: #"Test run with (\d+) tests? .*? after ([0-9.]+) seconds"#)
                if let m = stRx.matches(in: output, range: NSRange(output.startIndex..., in: output)).last {
                    let total = intGroup(output, m, 1) ?? 0
                    stats.passedCount = passed ? total : nil
                    if let secs = doubleGroup(output, m, 2) {
                        stats.durationMS = max(1, Int((secs * 1000).rounded()))
                    }
                }
            }

        case .vitest, .jest:
            // Vitest: "Tests  1 failed | 618 passed (619)" or "Tests  621 passed (621)"
            // Jest:   "Tests:       1 failed, 12 passed, 13 total"
            let lineRx = try! NSRegularExpression(pattern: #"(?m)^\s*Tests:?\s+(.+)$"#)
            if let m = lineRx.matches(in: output, range: NSRange(output.startIndex..., in: output)).last,
               let r = Range(m.range(at: 1), in: output) {
                let summary = String(output[r])
                stats.passedCount = firstIntMatching(#"(\d+)\s+passed"#, in: summary)
                stats.failedCount = firstIntMatching(#"(\d+)\s+failed"#, in: summary) ?? (passed ? 0 : nil)
                stats.skippedCount = firstIntMatching(#"(\d+)\s+(?:skipped|todo)"#, in: summary)
            }
            if let secStr = firstGroupMatching(#"Duration\s+([0-9.]+)s"#, in: output), let secs = Double(secStr) {
                stats.durationMS = max(1, Int((secs * 1000).rounded()))
            } else if let msStr = firstGroupMatching(#"Duration\s+([0-9.]+)ms"#, in: output), let ms = Double(msStr) {
                stats.durationMS = max(1, Int(ms.rounded()))
            }

        case .pytest:
            // unittest: "Ran 5 tests in 0.001s"
            let unitRx = try! NSRegularExpression(pattern: #"Ran (\d+) tests? in ([0-9.]+)s"#)
            if let m = unitRx.matches(in: output, range: NSRange(output.startIndex..., in: output)).last {
                let total = intGroup(output, m, 1) ?? 0
                let fails = (firstIntMatching(#"failures=(\d+)"#, in: output) ?? 0)
                    + (firstIntMatching(#"errors=(\d+)"#, in: output) ?? 0)
                stats.failedCount = fails
                stats.passedCount = max(0, total - fails)
                if let secs = doubleGroup(output, m, 2) {
                    stats.durationMS = max(1, Int((secs * 1000).rounded()))
                }
            } else {
                // pytest: "=== 2 failed, 14 passed, 1 skipped in 1.23s ==="
                stats.passedCount = firstIntMatching(#"(\d+)\s+passed"#, in: output)
                stats.failedCount = firstIntMatching(#"(\d+)\s+failed"#, in: output) ?? (passed ? 0 : nil)
                stats.skippedCount = firstIntMatching(#"(\d+)\s+skipped"#, in: output)
                if let secStr = firstGroupMatching(#"in\s+([0-9.]+)s"#, in: output), let secs = Double(secStr) {
                    stats.durationMS = max(1, Int((secs * 1000).rounded()))
                }
            }

        case .cargo:
            // cargo: "test result: ok. 12 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.12s"
            let rx = try! NSRegularExpression(
                pattern: #"test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored;.*?finished in ([0-9.]+)s"#
            )
            var p = 0, f = 0, s = 0
            var totalSec = 0.0
            let matches = rx.matches(in: output, range: NSRange(output.startIndex..., in: output))
            if !matches.isEmpty {
                for m in matches {
                    p += intGroup(output, m, 1) ?? 0
                    f += intGroup(output, m, 2) ?? 0
                    s += intGroup(output, m, 3) ?? 0
                    totalSec += doubleGroup(output, m, 4) ?? 0
                }
                stats.passedCount = p
                stats.failedCount = f
                stats.skippedCount = s > 0 ? s : nil
                stats.durationMS = max(1, Int((totalSec * 1000).rounded()))
            }

        case .go:
            let lines = output.components(separatedBy: .newlines)
            let passLines = lines.filter { $0.hasPrefix("--- PASS:") }.count
            let failLines = lines.filter { $0.hasPrefix("--- FAIL:") }.count
            let skipLines = lines.filter { $0.hasPrefix("--- SKIP:") }.count
            if passLines + failLines + skipLines > 0 {
                stats.passedCount = passLines
                stats.failedCount = failLines
                stats.skippedCount = skipLines > 0 ? skipLines : nil
            }
            let pkgRx = try! NSRegularExpression(pattern: #"(?m)^(?:ok|FAIL)\t\S+\t([0-9.]+)s"#)
            let pkgMatches = pkgRx.matches(in: output, range: NSRange(output.startIndex..., in: output))
            if !pkgMatches.isEmpty {
                let secs = pkgMatches.compactMap { doubleGroup(output, $0, 1) }.reduce(0, +)
                stats.durationMS = max(1, Int((secs * 1000).rounded()))
            }

        case .generic, .auto:
            break
        }
        return stats
    }

    // MARK: - Failure-Only Filtering (Strips Passing Chatter, Preserves Errors & Stack Traces)

    private static func extractFailureDetails(output: String, runner: TestRunnerKind) -> String {
        let lines = output.components(separatedBy: .newlines)
        var kept: [String] = []
        var inFailureBlock = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Always drop obvious passing test chatter & Swift build-progress noise.
            if isPassingChatter(trimmed, runner: runner) {
                if runner == .go && trimmed.hasPrefix("--- PASS:") { inFailureBlock = false }
                continue
            }

            switch runner {
            case .swift:
                if trimmed.contains("error:") || trimmed.contains("failed (") || trimmed.contains("XCTAssert")
                    || trimmed.contains("Fatal error") || trimmed.contains("Thread ") || trimmed.contains("✘")
                    || trimmed.hasPrefix("Test Suite '") && trimmed.contains("failed") {
                    kept.append(line)
                    inFailureBlock = true
                } else if inFailureBlock {
                    if trimmed.hasPrefix("Test Case '") && trimmed.contains("started.") {
                        inFailureBlock = false
                    } else if !trimmed.isEmpty {
                        kept.append(line)
                    }
                }

            case .vitest, .jest:
                if trimmed.hasPrefix("FAIL ") || trimmed.hasPrefix("× ") || trimmed.hasPrefix("✕ ")
                    || trimmed.contains("Failed Tests") || trimmed.contains("AssertionError")
                    || trimmed.contains("Error:") || trimmed.hasPrefix("Expected") || trimmed.hasPrefix("Received")
                    || trimmed.hasPrefix("❯ ") || trimmed.hasPrefix("at ") || trimmed.hasPrefix("⎯") {
                    kept.append(line)
                    inFailureBlock = true
                } else if inFailureBlock && !trimmed.isEmpty {
                    kept.append(line)
                }

            case .pytest:
                if trimmed.hasPrefix("==== FAILURES ====") || trimmed.hasPrefix("==== ERRORS ====")
                    || trimmed.hasPrefix("FAIL:") || trimmed.hasPrefix("ERROR:") || trimmed.hasPrefix("FAILED ")
                    || trimmed.hasPrefix("Traceback (") || trimmed.hasPrefix("E   ") || trimmed.hasPrefix("AssertionError") {
                    kept.append(line)
                    inFailureBlock = true
                } else if inFailureBlock {
                    if trimmed.hasPrefix("==== ") && trimmed.contains("short test summary") {
                        kept.append(line)
                    } else if !trimmed.isEmpty {
                        kept.append(line)
                    }
                }

            case .cargo:
                if trimmed.hasPrefix("failures:") || trimmed.contains("FAILED") || trimmed.hasPrefix("error[")
                    || trimmed.hasPrefix("error:") || trimmed.contains("panicked at") || trimmed.contains("assertion") {
                    kept.append(line)
                    inFailureBlock = true
                } else if inFailureBlock && !trimmed.isEmpty {
                    kept.append(line)
                }

            case .go:
                if trimmed.hasPrefix("--- FAIL:") || trimmed.hasPrefix("FAIL\t") || trimmed.contains("panic:")
                    || trimmed.contains("_test.go:") {
                    kept.append(line)
                    inFailureBlock = true
                } else if inFailureBlock && !trimmed.isEmpty {
                    kept.append(line)
                }

            case .generic, .auto:
                if !trimmed.isEmpty {
                    kept.append(line)
                }
            }
        }

        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !joined.isEmpty { return joined }
        // Fallback: keep last 40 non-empty lines so no failure ever hides behind an empty filter.
        let tail = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(40)
        return tail.joined(separator: "\n")
    }

    private static func isPassingChatter(_ trimmed: String, runner: TestRunnerKind) -> Bool {
        if trimmed.isEmpty { return false }
        // Drop Swift compiler warning snippets & build counter ticks.
        if trimmed.hasPrefix("[") && trimmed.contains("/") && trimmed.contains("]") && !trimmed.contains("FAIL") && !trimmed.contains("error") {
            return true
        }
        switch runner {
        case .swift:
            return (trimmed.hasPrefix("Test Case '") && (trimmed.contains("passed (") || trimmed.contains("started at")))
                || (trimmed.hasPrefix("Test Suite '") && (trimmed.contains("passed at") || trimmed.contains("started at")))
                || trimmed.hasPrefix("✔ ")
        case .vitest, .jest:
            return trimmed.hasPrefix("✓ ") || trimmed.hasPrefix("PASS ")
        case .pytest:
            return trimmed.hasSuffix("... ok") || trimmed.hasSuffix(" PASSED")
        case .cargo:
            return trimmed.hasPrefix("test ") && trimmed.hasSuffix("... ok")
        case .go:
            return trimmed.hasPrefix("=== RUN") || trimmed.hasPrefix("--- PASS:") || trimmed.hasPrefix("ok\t")
        case .generic, .auto:
            return false
        }
    }

    // MARK: - Summary Line & Safe Raw Log Artifact Persistence

    private static func formatSummaryLine(
        runner: TestRunnerKind,
        passed: Bool,
        exitCode: Int32,
        passedCount: Int?,
        failedCount: Int?,
        skippedCount: Int?,
        durationMS: Int?,
        rawLogPath: String?
    ) -> String {
        let icon = passed ? "✓" : "✗"
        let label = runner == .generic ? "gate" : runner.rawValue
        var parts: [String] = []
        if let p = passedCount {
            let f = failedCount ?? (passed ? 0 : 1)
            var counts = "\(p) passed, \(f) failed"
            if let s = skippedCount, s > 0 { counts += ", \(s) skipped" }
            parts.append(counts)
        } else {
            parts.append(passed ? "passed (exit 0)" : "failed (exit \(exitCode))")
        }
        if let ms = durationMS {
            if ms >= 1_000 {
                parts.append(String(format: "%.1fs", Double(ms) / 1_000))
            } else {
                parts.append("\(ms)ms")
            }
        }
        if let rawLogPath {
            parts.append("raw log: \(rawLogPath)")
        }
        return "\(icon) [\(label)] " + parts.joined(separator: " · ")
    }

    /// Writes already-redacted raw output into `~/.cache/Cantrip/test-logs/` with `O_CREAT|O_EXCL|O_NOFOLLOW` `0600`.
    private static func writeRawLog(_ safeContent: String, runner: TestRunnerKind, dirOverride: URL?) -> String? {
        let dir = dirOverride ?? CantripPaths.cache("test-logs", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        pruneExpiredLogs(in: dir)

        let stamp = Int(Date().timeIntervalSince1970)
        let fileURL = dir.appendingPathComponent("\(runner.rawValue)-\(stamp)-\(UUID().uuidString.prefix(8)).log")
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
            try? fm.removeItem(at: fileURL)
            return nil
        }
        let data = Data(safeContent.utf8)
        let written = data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(fd, base, data.count)
        }
        guard written == data.count else {
            try? fm.removeItem(at: fileURL)
            return nil
        }
        return fileURL.path
    }

    /// Removes expired (>24h) raw test log artifacts independently of new writes.
    @discardableResult
    static func pruneExpiredLogs(in dirOverride: URL? = nil, now: Date = Date()) -> Int {
        let dir = dirOverride ?? CantripPaths.cache("test-logs", isDirectory: true)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return 0 }
        let cutoff = now.addingTimeInterval(-maxArtifactAgeSeconds)
        var removed = 0
        for url in urls where url.pathExtension == "log" {
            if let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mod < cutoff {
                if (try? fm.removeItem(at: url)) != nil { removed += 1 }
            }
        }
        return removed
    }

    // MARK: - Regex Helpers

    private static func intGroup(_ text: String, _ match: NSTextCheckingResult, _ group: Int) -> Int? {
        guard group < match.numberOfRanges, let range = Range(match.range(at: group), in: text) else { return nil }
        return Int(text[range])
    }

    private static func doubleGroup(_ text: String, _ match: NSTextCheckingResult, _ group: Int) -> Double? {
        guard group < match.numberOfRanges, let range = Range(match.range(at: group), in: text) else { return nil }
        return Double(text[range])
    }

    private static func firstIntMatching(_ pattern: String, in text: String) -> Int? {
        firstGroupMatching(pattern, in: text).flatMap(Int.init)
    }

    private static func firstGroupMatching(_ pattern: String, in text: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let match = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
