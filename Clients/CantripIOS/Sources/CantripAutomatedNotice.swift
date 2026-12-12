import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// UI presentation model for automated wake-up prompts (`(Automated: …)`) shared by Cantrip Agent
/// (iOS/iPad/iPhone Duo), Cantrip Home Window (macOS), and Familiar.
/// Keeps the full raw prompt & log tail intact for the model and inspectable on tap/click.
struct CantripAutomatedNotice: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case wait
        case scheduledStep
        case automated
    }

    enum Tone: Equatable, Sendable {
        case neutral
        case success
        case warning
    }

    static let prefix = "(Automated:"

    let kind: Kind
    let title: String
    let detail: String?
    let exitCode: Int?
    let timedOut: Bool
    let stopped: Bool
    let duration: String?
    let scheduledFor: String?
    let logPath: String?
    let earlierCount: Int?
    let late: Bool
    let rawText: String

    var tone: Tone {
        switch kind {
        case .wait:
            if let exitCode {
                return exitCode == 0 ? .success : .warning
            }
            if timedOut || stopped { return .warning }
            return .neutral
        case .scheduledStep:
            return late ? .warning : .neutral
        case .automated:
            return .neutral
        }
    }

    var headline: String {
        switch kind {
        case .wait: return "Automated follow-up ran after wait"
        case .scheduledStep: return "Automated scheduled step"
        case .automated: return "Automated follow-up"
        }
    }

    var summary: String {
        switch kind {
        case .wait:
            return title.isEmpty ? headline : "\(headline): \(title)"
        case .scheduledStep:
            return title.isEmpty ? "Automated scheduled step ran" : "\(headline): \(title)"
        case .automated:
            return title.isEmpty ? "Automated follow-up ran" : "\(headline): \(title)"
        }
    }

    var statusChip: String? {
        switch kind {
        case .wait:
            if let exitCode { return exitCode == 0 ? "exit 0" : "Failed · exit \(exitCode)" }
            if timedOut { return "Timed out" }
            if stopped { return "Stopped" }
            return nil
        case .scheduledStep:
            if late {
                return scheduledFor.map { "Late · \($0)" } ?? "Late"
            }
            return scheduledFor
        case .automated:
            return nil
        }
    }

    var durationChip: String? {
        guard let duration = duration?.trimmingCharacters(in: .whitespacesAndNewlines),
              !duration.isEmpty else { return nil }
        return duration
    }

    var earlierChip: String? {
        guard let earlierCount, earlierCount > 0 else { return nil }
        return "+\(earlierCount) earlier"
    }

    var compactPreview: String {
        let base: String
        switch kind {
        case .wait:
            base = title.isEmpty ? "Automated follow-up after wait" : "Automated follow-up after wait: \(title)"
        case .scheduledStep:
            base = title.isEmpty ? "Scheduled step" : "Scheduled step: \(title)"
        case .automated:
            base = title.isEmpty ? "Automated follow-up" : "Automated: \(title)"
        }
        let meta = [statusChip, durationChip].compactMap { $0 }
        guard !meta.isEmpty else { return base }
        return "\(base) (\(meta.joined(separator: ", ")))"
    }

    /// Resolves structured host metadata when present, falling back retroactively to raw text parsing.
    static func resolve(text: String, metadata: CantripAutomatedNoticePayload?) -> CantripAutomatedNotice? {
        if let metadata, let kind = Kind(rawValue: metadata.kind) {
            return CantripAutomatedNotice(
                kind: kind,
                title: metadata.title.trimmingCharacters(in: .whitespacesAndNewlines),
                detail: metadata.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
                exitCode: metadata.exitCode,
                timedOut: metadata.timedOut == true,
                stopped: metadata.stopped == true,
                duration: metadata.duration?.trimmingCharacters(in: .whitespacesAndNewlines),
                scheduledFor: metadata.scheduledFor?.trimmingCharacters(in: .whitespacesAndNewlines),
                logPath: metadata.logPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                earlierCount: metadata.earlierCount,
                late: metadata.late == true,
                rawText: text
            )
        }
        return parse(text)
    }

    /// Parses `(Automated: …)` wake-up prompts while returning nil for ordinary user turns.
    static func parse(_ rawText: String) -> CantripAutomatedNotice? {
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
            return CantripAutomatedNotice(
                kind: .wait,
                title: title,
                detail: how.isEmpty ? nil : how,
                exitCode: exitCode,
                timedOut: timedOut,
                stopped: stopped,
                duration: duration,
                scheduledFor: nil,
                logPath: logPath,
                earlierCount: earlierCount,
                late: false,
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
            return CantripAutomatedNotice(
                kind: .scheduledStep,
                title: title,
                detail: scheduledFor.map { "Scheduled for \($0)" },
                exitCode: nil,
                timedOut: false,
                stopped: false,
                duration: nil,
                scheduledFor: scheduledFor,
                logPath: logPath,
                earlierCount: earlierCount,
                late: late,
                rawText: rawText
            )
        }

        return CantripAutomatedNotice(
            kind: .automated,
            title: inner,
            detail: nil,
            exitCode: nil,
            timedOut: false,
            stopped: false,
            duration: nil,
            scheduledFor: nil,
            logPath: logPath,
            earlierCount: earlierCount,
            late: false,
            rawText: rawText
        )
    }

    // MARK: - Internal helpers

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

extension EnvironmentValues {
    /// Opens automated notices as they appear (for render/layout verification tests).
    @Entry var cantripAutomatedNoticesExpanded = false
}

/// Compact, low-profile collapsible notice banner/pill for automated wake-up prompts.
/// Collapses long wait logs into a quiet scannable row while keeping the full message inspectable on tap/click.
struct CantripAutomatedNoticeRow: View {
    let notice: CantripAutomatedNotice
    var messageID: String? = nil
    var clock: String? = nil
    var images: [ChatMessageImage] = []
    var remote: CantripRemoteModel? = nil

    @State private var expanded: Bool
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.cantripAutomatedNoticesExpanded) private var startsExpanded
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    init(
        notice: CantripAutomatedNotice,
        messageID: String? = nil,
        clock: String? = nil,
        images: [ChatMessageImage] = [],
        remote: CantripRemoteModel? = nil,
        initiallyExpanded: Bool = false
    ) {
        self.notice = notice
        self.messageID = messageID
        self.clock = clock
        self.images = images
        self.remote = remote
        self._expanded = State(initialValue: initiallyExpanded)
    }

    private var isCompactLayout: Bool {
        #if os(iOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private var minHeaderHeight: CGFloat {
        #if os(macOS)
        return 36
        #else
        return 44
        #endif
    }

    private var accentColor: Color {
        switch notice.tone {
        case .success:
            return colorScheme == .dark ? CantripHomeTheme.connectedGreen : Color(red: 0.11, green: 0.52, blue: 0.25)
        case .warning:
            return colorScheme == .dark ? CantripHomeTheme.workingAmber : Color(red: 0.72, green: 0.40, blue: 0.0)
        case .neutral:
            return .secondary
        }
    }

    private var surfaceFill: Color {
        if notice.tone == .warning {
            return CantripHomeTheme.workingAmber.opacity(colorScheme == .dark ? 0.10 : 0.11)
        }
        return colorScheme == .dark ? Color.white.opacity(0.042) : Color.black.opacity(0.036)
    }

    private var borderStroke: Color {
        if notice.tone == .warning {
            return CantripHomeTheme.workingAmber.opacity(colorScheme == .dark ? 0.34 : 0.44)
        }
        return colorScheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.095)
    }

    private var mutedMetaColor: Color {
        colorScheme == .dark
            ? CantripHomeTheme.sectionHeaderText
            : Color(red: 0.30, green: 0.33, blue: 0.38)
    }

    private var subtitleTextColor: Color {
        colorScheme == .dark
            ? Color(red: 0.72, green: 0.75, blue: 0.80)
            : Color(red: 0.27, green: 0.30, blue: 0.36)
    }

    private var iconName: String {
        switch notice.kind {
        case .wait:
            switch notice.tone {
            case .success: return "clock.badge.checkmark"
            case .warning: return "clock.badge.exclamationmark"
            case .neutral: return "clock.arrow.circlepath"
            }
        case .scheduledStep:
            return notice.tone == .warning ? "clock.badge.exclamationmark" : "calendar.badge.clock"
        case .automated:
            return "bolt.circle"
        }
    }

    private var accessibilityLabelText: String {
        ([notice.summary, notice.statusChip, notice.durationChip, notice.earlierChip, clock]
            .compactMap { $0 })
            .joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    expanded.toggle()
                    if !expanded { copied = false }
                }
            } label: {
                headerContent
                    .padding(.horizontal, 11)
                    .padding(.vertical, isCompactLayout && !notice.title.isEmpty ? 8 : 7)
                    .frame(minHeight: minHeaderHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabelText)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hides the full automated prompt and log output" : "Shows the full automated prompt and log output")
            .accessibilityIdentifier(messageID.map { "cantrip.automatedNotice.\($0)" } ?? "cantrip.automatedNotice")

            if expanded {
                Divider().overlay(CantripHomeTheme.hairline(for: colorScheme))
                expandedContent
            }
        }
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if startsExpanded { expanded = true } }
    }

    @ViewBuilder
    private var headerContent: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: iconName)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(accentColor)
                    Text(verbatim: notice.summary)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    chevron
                }
                chipsRow
            }
        } else if isCompactLayout && !notice.title.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Image(systemName: iconName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(accentColor)
                    Text(verbatim: notice.headline)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.88))
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                    Spacer(minLength: 4)
                    if let chip = notice.statusChip {
                        statusPill(chip, tint: notice.tone == .neutral ? .secondary : accentColor)
                    }
                    chevron
                }
                HStack(spacing: 6) {
                    Text(verbatim: notice.title)
                        .font(.caption)
                        .foregroundStyle(subtitleTextColor)
                        .lineLimit(expanded ? nil : 1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    if let secondaryMeta = compactSecondaryMeta {
                        Text(verbatim: secondaryMeta)
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(mutedMetaColor)
                            .fixedSize()
                    }
                }
                .padding(.leading, 19)
            }
        } else {
            HStack(spacing: 7) {
                Image(systemName: iconName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(accentColor)
                Text(verbatim: notice.summary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(expanded ? nil : 1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 5) {
                    if let chip = notice.statusChip {
                        statusPill(chip, tint: notice.tone == .neutral ? .secondary : accentColor)
                    }
                    if let duration = notice.durationChip {
                        statusPill(duration, tint: .secondary)
                    }
                    if let earlier = notice.earlierChip {
                        statusPill(earlier, tint: .secondary)
                    }
                    if let clock {
                        Text(clock)
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(mutedMetaColor)
                    }
                    chevron
                }
                .fixedSize()
            }
        }
    }

    private var compactSecondaryMeta: String? {
        let parts = [notice.durationChip, notice.earlierChip, clock].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var chipsRow: some View {
        let items = [notice.statusChip, notice.durationChip, notice.earlierChip, clock].compactMap { $0 }
        if !items.isEmpty {
            Text(verbatim: items.joined(separator: " · "))
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(notice.tone == .warning ? accentColor : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(mutedMetaColor)
            .rotationEffect(.degrees(expanded ? 90 : 0))
    }

    private func statusPill(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.12), in: Capsule())
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let detail = notice.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let logPath = notice.logPath, !logPath.isEmpty {
                        Label((logPath as NSString).lastPathComponent, systemImage: "doc.text")
                            .font(.caption2)
                            .foregroundStyle(mutedMetaColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
                Button {
                    copyRawText()
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(minHeight: 28)
            }

            ScrollView {
                Text(verbatim: CantripTabMentions.plain(notice.rawText))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
            }
            .frame(maxHeight: 260)
            .background(
                colorScheme == .dark ? Color.black.opacity(0.28) : Color.black.opacity(0.045),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )

            if !images.isEmpty, let remote {
                ChatImageGallery(images: images, remote: remote)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
    }

    private func copyRawText() {
        let plain = CantripTabMentions.plain(notice.rawText)
        #if canImport(UIKit)
        UIPasteboard.general.string = plain
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plain, forType: .string)
        #endif
    }
}
