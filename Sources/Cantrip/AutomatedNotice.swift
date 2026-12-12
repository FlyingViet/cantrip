import Foundation

/// Additive structured metadata persisted on automated wake-up messages (e.g. `cantrip schedule wait`
/// or `cantrip schedule add`) and emitted over the Remote API. Older transcripts without this field
/// parse identically from the raw user message text via `AutomatedNotice.parse(_:)`.
struct AutomatedNoticeMetadata: Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case wait
        case scheduledStep
        case automated
    }

    var kind: Kind
    var title: String
    var detail: String? = nil
    var exitCode: Int? = nil
    var timedOut: Bool? = nil
    var stopped: Bool? = nil
    var duration: String? = nil
    var scheduledFor: String? = nil
    var logPath: String? = nil
    var earlierCount: Int? = nil
    var late: Bool? = nil
    var waitID: String? = nil

    var snapshot: [String: Any] {
        var object: [String: Any] = [
            "kind": kind.rawValue,
            "title": title,
        ]
        if let detail, !detail.isEmpty { object["detail"] = detail }
        if let exitCode { object["exitCode"] = exitCode }
        if let timedOut { object["timedOut"] = timedOut }
        if let stopped { object["stopped"] = stopped }
        if let duration, !duration.isEmpty { object["duration"] = duration }
        if let scheduledFor, !scheduledFor.isEmpty { object["scheduledFor"] = scheduledFor }
        if let logPath, !logPath.isEmpty { object["logPath"] = logPath }
        if let earlierCount, earlierCount > 0 { object["earlierCount"] = earlierCount }
        if let late { object["late"] = late }
        if let waitID, !waitID.isEmpty { object["waitID"] = waitID }
        return object
    }
}

/// UI presentation model for automated wake-up prompts (`(Automated: …)`).
/// Never modifies the raw prompt text delivered to the model or shown by `cantrip tab read`.
struct AutomatedNotice: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case neutral
        case success
        case warning
    }

    static let prefix = "(Automated:"

    let metadata: AutomatedNoticeMetadata
    let rawText: String

    var kind: AutomatedNoticeMetadata.Kind { metadata.kind }
    var title: String { metadata.title }
    var detail: String? { metadata.detail }
    var logPath: String? { metadata.logPath }

    var tone: Tone {
        switch metadata.kind {
        case .wait:
            if let code = metadata.exitCode {
                return code == 0 ? .success : .warning
            }
            if metadata.timedOut == true || metadata.stopped == true {
                return .warning
            }
            return .neutral
        case .scheduledStep:
            return metadata.late == true ? .warning : .neutral
        case .automated:
            return .neutral
        }
    }

    var summary: String {
        switch metadata.kind {
        case .wait:
            return metadata.title.isEmpty
                ? "Automated follow-up ran after wait"
                : "Automated follow-up ran after wait: \(metadata.title)"
        case .scheduledStep:
            return metadata.title.isEmpty
                ? "Automated scheduled step ran"
                : "Automated scheduled step: \(metadata.title)"
        case .automated:
            return metadata.title.isEmpty
                ? "Automated follow-up ran"
                : "Automated follow-up: \(metadata.title)"
        }
    }

    var statusChip: String? {
        switch metadata.kind {
        case .wait:
            if let code = metadata.exitCode { return code == 0 ? "exit 0" : "Failed · exit \(code)" }
            if metadata.timedOut == true { return "Timed out" }
            if metadata.stopped == true { return "Stopped" }
            return nil
        case .scheduledStep:
            if metadata.late == true {
                return metadata.scheduledFor.map { "Late · \($0)" } ?? "Late"
            }
            return metadata.scheduledFor
        case .automated:
            return nil
        }
    }

    var durationChip: String? {
        guard let duration = metadata.duration?.trimmingCharacters(in: .whitespacesAndNewlines),
              !duration.isEmpty else { return nil }
        return duration
    }

    var earlierChip: String? {
        guard let count = metadata.earlierCount, count > 0 else { return nil }
        return "+\(count) earlier"
    }

    /// Clean single-line preview for `currentTaskSummary` and thread quote pills.
    var compactPreview: String {
        let base: String
        switch metadata.kind {
        case .wait:
            base = metadata.title.isEmpty
                ? "Automated follow-up after wait"
                : "Automated follow-up after wait: \(metadata.title)"
        case .scheduledStep:
            base = metadata.title.isEmpty
                ? "Scheduled step"
                : "Scheduled step: \(metadata.title)"
        case .automated:
            base = metadata.title.isEmpty
                ? "Automated follow-up"
                : "Automated: \(metadata.title)"
        }
        let meta = [statusChip, durationChip].compactMap { $0 }
        guard !meta.isEmpty else { return base }
        return "\(base) (\(meta.joined(separator: ", ")))"
    }

    /// Automatic tab title when the first user prompt of a tab is an automated notice.
    static func tabTitle(for prompt: String) -> String {
        if let notice = parse(prompt) {
            let short: String
            switch notice.kind {
            case .wait:
                short = notice.title.isEmpty ? "Automated wait" : "Wait: \(notice.title)"
            case .scheduledStep:
                short = notice.title.isEmpty ? "Scheduled step" : "Scheduled: \(notice.title)"
            case .automated:
                short = notice.title.isEmpty ? "Automated follow-up" : "Auto: \(notice.title)"
            }
            return String(short.prefix(34))
        }
        return String(TabMentions.plain(prompt).prefix(34))
    }

    /// Builds additive metadata for a newly created user message, enriching with `waitNotice` when available.
    static func metadata(from rawText: String, waitNotice: WaitNotice? = nil) -> AutomatedNoticeMetadata? {
        if var parsed = parse(rawText)?.metadata {
            if let waitNotice {
                if !waitNotice.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parsed.title = waitNotice.title.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                parsed.waitID = waitNotice.waitID.uuidString
                if parsed.logPath == nil, let firstFile = waitNotice.files.first, !firstFile.isEmpty {
                    parsed.logPath = firstFile
                }
            }
            return parsed
        }
        guard let waitNotice else { return nil }
        return AutomatedNoticeMetadata(
            kind: .wait,
            title: waitNotice.title.trimmingCharacters(in: .whitespacesAndNewlines),
            detail: waitNotice.ended.isEmpty ? nil : waitNotice.ended,
            logPath: waitNotice.files.first,
            earlierCount: waitNotice.earlier.isEmpty ? nil : waitNotice.earlier.count,
            waitID: waitNotice.waitID.uuidString
        )
    }

    /// Resolves structured metadata when present, falling back to retroactive text parsing.
    static func resolve(text: String, metadata: AutomatedNoticeMetadata?) -> AutomatedNotice? {
        if let metadata {
            return AutomatedNotice(metadata: metadata, rawText: text)
        }
        return parse(text)
    }

    /// Parses `(Automated: …)` wake-up prompts while returning nil for ordinary user messages.
    static func parse(_ rawText: String) -> AutomatedNotice? {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }

        guard let header = extractBalancedHeader(from: trimmed) else { return nil }
        var inner = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }
        if inner.hasSuffix(".") {
            inner.removeLast()
            inner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let logPath = extractLogPath(from: normalized)
        let earlierCount = extractEarlierCount(from: normalized)

        if inner.hasPrefix("your wait ") {
            let body = String(inner.dropFirst("your wait ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let (title, how) = parseWaitTitleAndHow(body)
            let exitCode = extractExitCode(from: how)
            let lowerHow = how.lowercased()
            let timedOut = lowerHow.contains("deadline") || lowerHow.contains("timed out")
            let stopped = !timedOut && exitCode == nil
                && (lowerHow.contains("without an exit status") || lowerHow.contains("stopped or killed"))
            let duration = extractDuration(from: how)
            return AutomatedNotice(
                metadata: AutomatedNoticeMetadata(
                    kind: .wait,
                    title: title,
                    detail: how.isEmpty ? nil : how,
                    exitCode: exitCode,
                    timedOut: timedOut ? true : nil,
                    stopped: stopped ? true : nil,
                    duration: duration,
                    logPath: logPath,
                    earlierCount: earlierCount
                ),
                rawText: rawText
            )
        }

        let stepPrefix = "the step you scheduled for "
        if inner.hasPrefix(stepPrefix) {
            let body = String(inner.dropFirst(stepPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let scheduledFor: String?
            let title: String
            if let range = body.range(of: " is due:") {
                let clock = String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                scheduledFor = clock.isEmpty ? nil : clock
                title = String(body[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                scheduledFor = nil
                title = body
            }
            let late = normalized.contains("(Delivered late:")
                || normalized.contains("(Home background runs were still running")
            return AutomatedNotice(
                metadata: AutomatedNoticeMetadata(
                    kind: .scheduledStep,
                    title: title,
                    detail: scheduledFor.map { "Scheduled for \($0)" },
                    scheduledFor: scheduledFor,
                    logPath: logPath,
                    earlierCount: earlierCount,
                    late: late ? true : nil
                ),
                rawText: rawText
            )
        }

        return AutomatedNotice(
            metadata: AutomatedNoticeMetadata(
                kind: .automated,
                title: inner,
                logPath: logPath,
                earlierCount: earlierCount
            ),
            rawText: rawText
        )
    }

    // MARK: - Internal helpers

    /// Extracts `<inner>` from `(Automated: <inner>)` on the opening paragraph using balanced parens.
    private static func extractBalancedHeader(from trimmed: String) -> String? {
        guard trimmed.first == "(" else { return nil }
        let firstParagraph: Substring
        if let breakRange = trimmed.range(of: "\n\n") {
            firstParagraph = trimmed[..<breakRange.lowerBound]
        } else {
            firstParagraph = trimmed[...]
        }
        var depth = 0
        var closeIndex: String.Index?
        var idx = firstParagraph.startIndex
        while idx < firstParagraph.endIndex {
            let ch = firstParagraph[idx]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    closeIndex = idx
                    break
                }
            }
            idx = firstParagraph.index(after: idx)
        }
        guard let closeIndex else { return nil }
        let contentStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
        guard contentStart <= closeIndex else { return nil }
        return String(trimmed[contentStart..<closeIndex])
    }

    private static func parseWaitTitleAndHow(_ body: String) -> (title: String, how: String) {
        if body.hasPrefix("“"), let endRange = body.range(of: "” ended:") {
            let start = body.index(after: body.startIndex)
            let title = String(body[start..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let how = String(body[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (title, how)
        }
        if body.hasPrefix("\""), let endRange = body.range(of: "\" ended:") {
            let start = body.index(after: body.startIndex)
            let title = String(body[start..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let how = String(body[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (title, how)
        }
        if let endRange = body.range(of: " ended:") {
            let rawTitle = String(body[..<endRange.lowerBound])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
            let how = String(body[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (rawTitle, how)
        }
        return (body.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”").union(.whitespacesAndNewlines)), "")
    }

    private static func extractExitCode(from how: String) -> Int? {
        guard let match = firstCapture(#"exited with status (-?\d+)"#, in: how) else { return nil }
        return Int(match)
    }

    private static func extractDuration(from how: String) -> String? {
        firstCapture(
            #"\bafter\s+(?:about\s+)?(\d+(?:\.\d+)?\s*(?:s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)(?:\s+\d+\s*(?:s|sec|m|min|h|hr))?)\b"#,
            in: how
        )
    }

    private static func extractLogPath(from text: String) -> String? {
        firstCapture(#"Its last output \(([^)\n]+)\):"#, in: text)
    }

    private static func extractEarlierCount(from text: String) -> Int? {
        guard let match = firstCapture(#"This notice replaces (\d+) earlier one"#, in: text),
              let count = Int(match), count > 0 else { return nil }
        return count
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let captured = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        return captured.isEmpty ? nil : captured
    }
}
