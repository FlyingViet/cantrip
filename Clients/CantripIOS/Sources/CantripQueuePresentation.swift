import Foundation
import SwiftUI

/// Pure presentation models and formatting rules for Cantrip's Queue UI (shared by Cantrip Agent
/// iOS/iPhone Duo, Familiar, and the Mac's Home window). Keeps queue cards summary-first, scannable,
/// and deterministic across live polling updates.
enum CantripQueueTone: Equatable {
    case accent
    case info
    case waiting
    case warning
    case danger
    case neutral

    var tint: Color {
        switch self {
        case .accent: return .accentColor
        case .info: return CantripChildTabStyle.lane
        case .waiting: return CantripHomeTheme.waitingIndigo
        case .warning: return CantripChildTabStyle.work
        case .danger: return CantripChildTabStyle.bad
        case .neutral: return .secondary
        }
    }

    var background: Color {
        switch self {
        case .accent: return Color.accentColor.opacity(0.14)
        case .info: return CantripChildTabStyle.lane.opacity(0.14)
        case .waiting: return CantripHomeTheme.waitingIndigo.opacity(0.15)
        case .warning: return CantripChildTabStyle.work.opacity(0.14)
        case .danger: return CantripChildTabStyle.bad.opacity(0.14)
        case .neutral: return CantripChildTabStyle.neutralFill
        }
    }
}

struct CantripQueuePill: Equatable, Identifiable {
    let id: String
    let label: String
    let icon: String
    let tone: CantripQueueTone
}

/// Summary-first view model for a single queued prompt or Home handoff.
struct CantripQueueItemSummary: Equatable {
    let title: String
    let excerpt: String?
    let isHandoff: Bool
    let isWaitNotice: Bool
    let dependsOn: [String]
    let mergedCount: Int?
    let batchedWithCount: Int?

    static let maxVisiblePills = 3
    private static let handoffBoilerplatePrefix = "(Handed off by"
    private static let dependsOnPrefix = "Depends on:"

    static func make(for prompt: CantripRemoteQueuedPrompt) -> CantripQueueItemSummary {
        let plain = CantripTabMentions.plain(prompt.presentedText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isHandoff = prompt.handoffID != nil || plain.hasPrefix(handoffBoilerplatePrefix)
        let isWaitNotice = prompt.isWaitNotice == true || plain.hasPrefix("(Automated: your wait ")
        let parsedDeps = extractDependencies(from: plain)
        let deps = (prompt.dependsOn?.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }).flatMap {
            $0.isEmpty ? nil : $0
        } ?? parsedDeps
        let merged = prompt.mergedCount ?? inferredMergedCount(from: plain)
        let autoNotice = CantripAutomatedNotice.parse(plain)
        let body = cleanedBody(from: plain)
        let title = resolveTitle(prompt: prompt, cleanedBody: body, isWaitNotice: isWaitNotice, autoNotice: autoNotice)
        let excerpt = resolveExcerpt(cleanedBody: body, title: title, autoNotice: autoNotice)
        return CantripQueueItemSummary(
            title: title,
            excerpt: excerpt,
            isHandoff: isHandoff,
            isWaitNotice: isWaitNotice,
            dependsOn: deps,
            mergedCount: merged.flatMap { $0 >= 2 ? $0 : nil },
            batchedWithCount: prompt.batchedWithCount.flatMap { $0 >= 2 ? $0 : nil }
        )
    }

    /// Whether this item can be forked into a child tab right now.
    static func isForkEligible(
        prompt: CantripRemoteQueuedPrompt,
        summary: CantripQueueItemSummary,
        supportsChildTabs: Bool,
        unavailableReason: String?
    ) -> Bool {
        guard supportsChildTabs, unavailableReason == nil else { return false }
        guard !summary.isWaitNotice, summary.dependsOn.isEmpty else { return false }
        let trimmed = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.hasPrefix("/") && !trimmed.hasPrefix("!")
    }

    /// Up to 3 semantic pills (state -> structure -> plan) plus overflow count.
    func pills(
        for prompt: CantripRemoteQueuedPrompt,
        index: Int,
        isPaused: Bool,
        activeWaitHold: Bool,
        childMergeHold: Bool
    ) -> (visible: [CantripQueuePill], overflowCount: Int) {
        var all: [CantripQueuePill] = []
        if isWaitNotice {
            all.append(CantripQueuePill(id: "wait-notice", label: "Wait notice", icon: "bell.badge", tone: .info))
        } else if index == 0 {
            if isPaused {
                all.append(CantripQueuePill(id: "paused", label: "Paused", icon: "pause.circle", tone: .warning))
            } else if childMergeHold {
                all.append(CantripQueuePill(id: "child-merge", label: "Child merging", icon: CantripChildTabStyle.glyph, tone: .warning))
            } else if activeWaitHold {
                all.append(CantripQueuePill(id: "wait-hold", label: "Waiting on wait", icon: "hourglass", tone: .waiting))
            } else {
                all.append(CantripQueuePill(id: "next", label: "Next", icon: "arrow.right.circle", tone: .accent))
            }
        }
        if dependsOn.count == 1 {
            all.append(CantripQueuePill(
                id: "depends",
                label: "Depends on: \(Self.shortened(dependsOn[0], limit: 34))",
                icon: "link",
                tone: .warning
            ))
        } else if dependsOn.count > 1 {
            all.append(CantripQueuePill(
                id: "depends",
                label: "Blocked by \(dependsOn.count)",
                icon: "link",
                tone: .warning
            ))
        }
        if let mergedCount, mergedCount >= 2 {
            all.append(CantripQueuePill(id: "merged", label: "Merged ×\(mergedCount)", icon: "arrow.triangle.merge", tone: .info))
        }
        if let batchedWithCount, batchedWithCount >= 2 {
            all.append(CantripQueuePill(id: "batch", label: "Batch ×\(batchedWithCount)", icon: "square.stack.3d.up", tone: .info))
        } else if prompt.plan?.kind == .batch {
            all.append(CantripQueuePill(id: "batch", label: "Batched", icon: "square.stack.3d.up", tone: .info))
        }
        if let plan = prompt.plan {
            switch plan.kind {
            case .fork where dependsOn.isEmpty && !isWaitNotice:
                all.append(CantripQueuePill(id: "plan-fork", label: "Child tab suggested", icon: CantripChildTabStyle.glyph, tone: .info))
            case .wait:
                all.append(CantripQueuePill(id: "plan-wait", label: "Waiting", icon: "clock", tone: .neutral))
            case .fork, .batch, .queue, .other:
                break
            }
        }
        let visible = Array(all.prefix(Self.maxVisiblePills))
        return (visible, max(0, all.count - visible.count))
    }

    private static func resolveTitle(
        prompt: CantripRemoteQueuedPrompt,
        cleanedBody: String,
        isWaitNotice: Bool,
        autoNotice: CantripAutomatedNotice?
    ) -> String {
        if isWaitNotice, let waitTitle = prompt.waitNoticeTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !waitTitle.isEmpty {
            return waitTitle
        }
        if let autoNotice, !autoNotice.title.isEmpty {
            return shortened(singleLine(autoNotice.title), limit: 96)
        }
        if let summary = prompt.handoffSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return shortened(singleLine(summary), limit: 96)
        }
        if let planTitle = prompt.plan?.title.trimmingCharacters(in: .whitespacesAndNewlines), !planTitle.isEmpty {
            return shortened(singleLine(planTitle), limit: 96)
        }
        let firstLine = cleanedBody
            .components(separatedBy: .newlines)
            .map { stripMarkdownPrefix($0) }
            .first { !$0.isEmpty } ?? ""
        if !firstLine.isEmpty {
            return shortened(firstSentence(of: firstLine), limit: 96)
        }
        if let images = prompt.images, !images.isEmpty {
            return images.count == 1 ? "Attached image" : "\(images.count) attached images"
        }
        return "Queued prompt"
    }

    private static func resolveExcerpt(cleanedBody: String, title: String, autoNotice: CantripAutomatedNotice?) -> String? {
        if let autoNotice {
            let summary = (autoNotice.detail?.isEmpty == false ? autoNotice.detail : nil) ?? autoNotice.compactPreview
            let trimmed = singleLine(summary)
            return trimmed.isEmpty ? nil : shortened(trimmed, limit: 160)
        }
        let condensed = singleLine(
            cleanedBody
                .components(separatedBy: .newlines)
                .map { stripMarkdownPrefix($0) }
                .filter { !$0.isEmpty }
                .prefix(4)
                .joined(separator: " ")
        )
        guard !condensed.isEmpty else { return nil }
        let normalizedTitle = title.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "….")))
        let normalizedBody = condensed.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "….")))
        if normalizedBody.caseInsensitiveCompare(normalizedTitle) == .orderedSame {
            return nil
        }
        if condensed.hasPrefix(normalizedTitle) {
            var remainder = String(condensed.dropFirst(normalizedTitle.count))
            let leadingSeparators = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".:-—"))
            while let first = remainder.unicodeScalars.first, leadingSeparators.contains(first) {
                remainder.removeFirst()
            }
            remainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty { return nil }
            return shortened(remainder, limit: 160)
        }
        return shortened(condensed, limit: 160)
    }

    private static func cleanedBody(from plain: String) -> String {
        var paragraphs = plain.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let first = paragraphs.first, first.hasPrefix(handoffBoilerplatePrefix) {
            paragraphs.removeFirst()
        }
        paragraphs.removeAll { paragraph in
            paragraph.hasPrefix(dependsOnPrefix)
                || paragraph.hasPrefix("The user's message in Cantrip Home")
                || paragraph.hasPrefix("When you finish, end your final reply")
                || paragraph.hasPrefix("(Coding Specialist Agents")
                || paragraph.hasPrefix("(Persistent memory")
        }
        if paragraphs.isEmpty { return plain }
        var first = paragraphs[0]
        if first.hasPrefix("Goal:") {
            first = String(first.dropFirst("Goal:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            paragraphs[0] = first
        } else if first.hasPrefix("Consolidated request (") {
            if let colon = first.firstIndex(of: ":") {
                let tail = String(first[first.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { paragraphs[0] = tail }
            }
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private static func extractDependencies(from text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for paragraph in text.components(separatedBy: "\n\n") {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(dependsOnPrefix) else { continue }
            let body = String(trimmed.dropFirst(dependsOnPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, seen.insert(body.lowercased()).inserted else { continue }
            result.append(body)
        }
        return result
    }

    private static func inferredMergedCount(from text: String) -> Int? {
        guard let range = text.range(of: #"merged from (\d+) queued items"#, options: .regularExpression),
              let digits = text[range].split(separator: " ").dropFirst(2).first,
              let count = Int(digits), count >= 2 else { return nil }
        return count
    }

    private static func stripMarkdownPrefix(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        while text.hasPrefix(">") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if let range = text.range(of: #"^#{1,6}[ \t]+"#, options: .regularExpression) {
            text.removeSubrange(range)
        } else if let range = text.range(of: #"^([-*+]|\d{1,9}[.)])[ \t]+"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func firstSentence(of line: String) -> String {
        guard line.count > 72 else { return line }
        if let range = line.range(of: #"[.!?](?=\s|$)"#, options: .regularExpression),
           line.distance(from: line.startIndex, to: range.lowerBound) >= 18 {
            return String(line[..<range.upperBound])
        }
        return line
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func shortened(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = text.prefix(limit)
        if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) > limit / 2 {
            return String(prefix[..<space]).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
        }
        return String(prefix).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Top status banner for the Queue sheet: one persistent banner, at most one queue-wide action.
struct CantripQueueBanner: Equatable {
    enum Kind: Equatable {
        case paused, failedHold, childMergeHold, activeWait, streaming, otherHold
    }
    enum Action: Equatable {
        case resume, pause
    }

    let kind: Kind
    let icon: String
    let tone: CantripQueueTone
    let title: String
    let subtitle: String?
    let waitTitles: [String]
    let action: Action?

    static func make(for session: CantripRemoteSession) -> CantripQueueBanner? {
        let count = session.queuedCount
        let countLabel = "\(count) \(count == 1 ? "message" : "messages")"
        let canPause = session.supportsQueuePauseControl == true && count > 0

        if session.queuePaused == true {
            return CantripQueueBanner(
                kind: .paused,
                icon: "pause.circle.fill",
                tone: .warning,
                title: "Queue paused",
                subtitle: session.isStreaming
                    ? "Current work continues unaffected; queued items wait for Resume."
                    : "Tap Resume to run from #1, or Send now on a single item.",
                waitTitles: [],
                action: .resume
            )
        }
        if session.queueHeldByFailedRun == true {
            return CantripQueueBanner(
                kind: .failedHold,
                icon: "exclamationmark.triangle.fill",
                tone: .danger,
                title: "Queue stopped after an error",
                subtitle: session.currentTaskSummary ?? session.deliveryStatus
                    ?? "Continue the stopped run in chat, or Send now on a queued item.",
                waitTitles: [],
                action: nil
            )
        }
        if session.childMergeHold == true {
            return CantripQueueBanner(
                kind: .childMergeHold,
                icon: CantripChildTabStyle.glyph,
                tone: .info,
                title: "Waiting for child tab to merge",
                subtitle: session.currentTaskSummary ?? "Queued items resume automatically once the merge finishes.",
                waitTitles: [],
                action: canPause ? .pause : nil
            )
        }
        let waitTitles = (session.activeWaitTitles ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let waitCount = max(session.activeWaitCount ?? 0, waitTitles.count)
        if waitCount > 0 {
            let title: String
            let subtitle: String
            if waitCount == 1, let only = waitTitles.first {
                title = "Waiting for “\(only)”"
                subtitle = "\(countLabel) will run once this wait finishes."
            } else if waitCount > 1 {
                title = "Waiting on \(waitCount) active waits"
                subtitle = "\(countLabel) will run once all waits finish."
            } else {
                title = "Waiting on an active wait"
                subtitle = session.deliveryStatus ?? "\(countLabel) will run once the wait finishes."
            }
            return CantripQueueBanner(
                kind: .activeWait,
                icon: "hourglass",
                tone: .waiting,
                title: title,
                subtitle: subtitle,
                waitTitles: waitTitles,
                action: canPause ? .pause : nil
            )
        }
        if session.isStreaming {
            let subtitle: String
            if let task = session.currentTaskSummary, !task.isEmpty {
                subtitle = task
            } else if let status = session.status, !status.isEmpty {
                subtitle = "\(status) · \(countLabel) will follow"
            } else {
                subtitle = "\(countLabel) will follow in order."
            }
            return CantripQueueBanner(
                kind: .streaming,
                icon: "bolt.circle.fill",
                tone: .accent,
                title: "Current task running",
                subtitle: subtitle,
                waitTitles: [],
                action: canPause ? .pause : nil
            )
        }
        if let reason = session.queueHoldReason, !reason.isEmpty {
            return CantripQueueBanner(
                kind: .otherHold,
                icon: "clock.fill",
                tone: .warning,
                title: "Queue held",
                subtitle: session.deliveryStatus ?? "Waiting: \(reason).",
                waitTitles: [],
                action: nil
            )
        }
        return nil
    }
}

/// Pure ordering helpers so merge & drag-to-reorder preserve exact queue order.
enum CantripQueueOrder {
    /// Returns selected IDs ordered by their position in `queued` (never tap order).
    static func orderedMergeIDs(selected: Set<String>, in queued: [CantripRemoteQueuedPrompt]) -> [String] {
        queued.map(\.id).filter { selected.contains($0) }
    }

    /// Computes full ordered ID list after moving `source` offsets to `destination`.
    static func reorderedIDs(
        from queued: [CantripRemoteQueuedPrompt],
        moveOffsets source: IndexSet,
        toOffset destination: Int
    ) -> [String] {
        var ids = queued.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        return ids
    }

    /// Moves `id` to top (`toTop == true`) or bottom (`toTop == false`).
    static func movedToEdge(id: String, toTop: Bool, in queued: [CantripRemoteQueuedPrompt]) -> [String] {
        var ids = queued.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return ids }
        ids.remove(at: index)
        if toTop { ids.insert(id, at: 0) } else { ids.append(id) }
        return ids
    }

    /// Applies an optimistic local order onto incoming server items without dropping new items
    /// or reviving removed ones.
    static func applyingOptimisticOrder(
        _ order: [String]?,
        to queued: [CantripRemoteQueuedPrompt]
    ) -> [CantripRemoteQueuedPrompt] {
        guard let order, !order.isEmpty else { return queued }
        let byID = Dictionary(uniqueKeysWithValues: queued.map { ($0.id, $0) })
        var seen = Set<String>()
        var result: [CantripRemoteQueuedPrompt] = []
        for id in order {
            if let item = byID[id], seen.insert(id).inserted { result.append(item) }
        }
        for item in queued where seen.insert(item.id).inserted { result.append(item) }
        return result
    }
}
