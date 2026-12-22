import SwiftUI
import MarkdownUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Formatting helpers (timestamps & durations)

enum CantripActivityTimeFormat {
    private static let clockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df
    }()

    static func clock(_ unixSeconds: TimeInterval?) -> String? {
        guard let unixSeconds, unixSeconds.isFinite, unixSeconds > 0 else { return nil }
        return clockFormatter.string(from: Date(timeIntervalSince1970: unixSeconds))
    }

    static func duration(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded(.down))
        if total < 60 {
            return String(format: "0:%02d", total)
        }
        let mins = total / 60
        let secs = total % 60
        if mins < 60 {
            return "\(mins)m \(String(format: "%02d", secs))s"
        }
        let hours = mins / 60
        let remMins = mins % 60
        return "\(hours)h \(remMins)m"
    }

    static func liveDuration(startedAt: TimeInterval?, finishedAt: TimeInterval?, now: Date) -> String? {
        guard let startedAt, startedAt.isFinite, startedAt > 0 else { return nil }
        let end = finishedAt ?? now.timeIntervalSince1970
        return duration(max(0, end - startedAt))
    }
}

// MARK: - Turn Activity Model (Option 1 — Cantrip iOS / Duo / macOS Home Window)

struct CantripTurnActivityModel: Equatable {
    enum SummaryTone: Equatable {
        case muted, active, warning, danger
    }

    let messageID: String
    let sessionID: String?
    let turnTitle: String
    let createdAt: TimeInterval?
    let completedAt: TimeInterval?
    let isStreaming: Bool
    let timeline: [CantripTurnActivityEvent]
    let builds: [CantripRemoteBuildRun]
    let notesText: String?
    let noteCount: Int
    let reasoningBytes: Int?
    let activitiesByID: [String: CantripRemoteActivity]

    var buildEvents: [CantripTurnActivityEvent] { timeline.filter { $0.kind == "build" } }
    var consultationEvents: [CantripTurnActivityEvent] { timeline.filter { $0.kind == "consultation" } }
    var stepEvents: [CantripTurnActivityEvent] {
        timeline.filter { $0.kind == "step" || $0.kind == "subagent" || $0.kind == "reasoning" || $0.kind == "note" }
    }

    var hasActivity: Bool {
        !timeline.isEmpty
            || (reasoningBytes ?? 0) > 0
            || !(notesText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var activeCount: Int {
        timeline.filter(\.isActive).count
    }

    var isRunning: Bool {
        isStreaming || activeCount > 0
    }

    var latestBuildEvent: CantripTurnActivityEvent? {
        buildEvents.last(where: \.isActive) ?? buildEvents.last
    }

    var resolvedEarlierFailedBuilds: [CantripTurnActivityEvent] {
        guard let latest = latestBuildEvent, latest.state == "succeeded" else { return [] }
        return buildEvents.filter { $0.id != latest.id && $0.state == "failed" }
    }

    var hasUnresolvedFailure: Bool {
        if let latest = latestBuildEvent, latest.state == "failed" { return true }
        return consultationEvents.contains { $0.state == "failed" }
    }

    var needsInput: Bool {
        consultationEvents.contains { $0.state == "needsInput" }
    }

    var totalItemCount: Int {
        max(timeline.count - resolvedEarlierFailedBuilds.count, noteCount)
    }

    var progressFraction: Double? {
        guard isRunning else { return nil }
        if let runningBuild = builds.last(where: { $0.state == "running" }) {
            if let step = runningBuild.step, step.total > 0 {
                let value = Double(step.current) / Double(step.total)
                return value.isFinite ? max(0.08, min(1.0, value)) : nil
            }
            if let start = runningBuild.startedAt, let exp = runningBuild.expectedSeconds, exp > 0,
               start.isFinite, exp.isFinite {
                let elapsed = max(0, Date().timeIntervalSince1970 - start)
                let value = elapsed / exp
                return value.isFinite ? max(0.08, min(0.95, value)) : nil
            }
        }
        if !consultationEvents.isEmpty {
            let done = consultationEvents.filter { !$0.isActive }.count
            if done > 0, done < consultationEvents.count {
                return Double(done) / Double(consultationEvents.count)
            }
        }
        return nil
    }

    /// Maps each assistant message ID to its folded `isAsk` consultation `.handoff` results,
    /// returning the set of `.handoff` message IDs absorbed into those assistant turns.
    static func foldConsultations(in messages: [CantripRemoteMessage]) -> (byOwner: [String: [CantripRemoteHandoffResult]], foldedIDs: Set<String>) {
        var byOwner: [String: [CantripRemoteHandoffResult]] = [:]
        var foldedIDs: Set<String> = []
        let assistantIDs = Set(messages.filter(\.isAssistantReply).map(\.id))

        for (index, msg) in messages.enumerated() {
            guard msg.isHandoffResult, let result = msg.handoffResult, result.isAsk else { continue }
            var owner: String?
            if let explicit = msg.activityOwnerMessageID, assistantIDs.contains(explicit) {
                owner = explicit
            } else if let threadID = msg.threadID {
                owner = messages.last(where: { $0.isAssistantReply && $0.threadID == threadID })?.id
            }
            if owner == nil {
                owner = messages[..<index].last(where: \.isAssistantReply)?.id
                    ?? messages[(index + 1)...].first(where: \.isAssistantReply)?.id
            }
            if let owner {
                byOwner[owner, default: []].append(result)
                foldedIDs.insert(msg.id)
            }
        }
        return (byOwner, foldedIDs)
    }

    static func make(
        message: CantripRemoteMessage,
        sessionID: String?,
        foldedConsultations: [CantripRemoteHandoffResult],
        streaming: Bool,
        isLocalPrivate: Bool
    ) -> CantripTurnActivityModel {
        // Deduplicate incoming timeline events by `id` (keeping the latest entry) so live SSE +
        // poll merges can never pass duplicate IDs into SwiftUI `ForEach`.
        var events: [CantripTurnActivityEvent] = []
        var indexByID: [String: Int] = [:]
        for ev in message.activityTimeline ?? [] {
            if let existing = indexByID[ev.id] {
                events[existing] = ev
            } else {
                indexByID[ev.id] = events.count
                events.append(ev)
            }
        }
        var seen = Set(indexByID.keys)
        var seq = (events.map(\.sequence).max() ?? 0) + 1

        // Backfill structured builds if the host didn't populate activityTimeline.
        let builds = message.builds ?? []
        for run in builds {
            let eid = "build:\(run.id)"
            guard !seen.contains(eid) else { continue }
            seen.insert(eid)
            let anchor = run.finishedAt ?? run.startedAt ?? message.createdAt ?? 0
            events.append(CantripTurnActivityEvent(
                id: eid,
                kind: "build",
                title: run.title,
                detail: run.project,
                state: run.state,
                startedAt: run.startedAt,
                finishedAt: run.finishedAt,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: run.duration,
                exitCode: run.exitCode,
                project: run.project,
                isTransfer: run.isTransfer,
                logText: run.logText,
                activityID: run.id
            ))
            seq += 1
        }

        // Backfill legacy build CardDocument if connected to an older Mac host without `builds`.
        if builds.isEmpty, let cards = message.cards {
            let iso = ISO8601DateFormatter()
            for card in cards where card.type == "build" || card.type == "transfer" {
                let eid = "build:\(card.id)"
                guard !seen.contains(eid) else { continue }
                seen.insert(eid)
                let title = card.blocks.first(where: { $0.type == "header" })?.title ?? card.source?.name ?? "Build"
                let progress = card.blocks.first(where: { $0.type == "progress" })
                let startSec = progress?.startedAt.flatMap { iso.date(from: $0)?.timeIntervalSince1970 }
                let endSec = progress?.finishedAt.flatMap { iso.date(from: $0)?.timeIntervalSince1970 }
                let stateRaw: String = {
                    if endSec == nil && progress?.tone == nil { return "running" }
                    switch progress?.tone {
                    case "negative": return "failed"
                    case "warning": return "stopped"
                    case "positive": return "succeeded"
                    default: return endSec == nil ? "running" : "succeeded"
                    }
                }()
                let anchor = endSec ?? startSec ?? message.createdAt ?? 0
                let dur: Double? = (startSec != nil && endSec != nil) ? max(0, endSec! - startSec!) : nil
                events.append(CantripTurnActivityEvent(
                    id: eid,
                    kind: "build",
                    title: title,
                    detail: progress?.detail,
                    state: stateRaw,
                    startedAt: startSec,
                    finishedAt: endSec,
                    timelineAt: anchor,
                    sequence: seq,
                    durationSeconds: dur,
                    isTransfer: card.type == "transfer"
                ))
                seq += 1
            }
        }

        // Backfill reasoning steps if absent from activityTimeline.
        let rSteps = CantripReasoningFormat.steps(for: message, thinking: message.thinking)
        for (idx, step) in rSteps.enumerated() {
            let num = step.number ?? (idx + 1)
            let eid = "reasoning:\(num)"
            if let existingIdx = indexByID[eid] {
                if (events[existingIdx].detail ?? "").isEmpty, !step.text.isEmpty {
                    events[existingIdx].detail = step.text
                }
                continue
            }
            indexByID[eid] = events.count
            seen.insert(eid)
            let ts = step.timestamp ?? message.createdAt ?? 0
            events.append(CantripTurnActivityEvent(
                id: eid,
                kind: "reasoning",
                title: step.title,
                detail: step.text.isEmpty ? nil : step.text,
                state: streaming && idx == rSteps.count - 1 ? "running" : "completed",
                startedAt: step.timestamp,
                finishedAt: step.timestamp,
                timelineAt: ts,
                sequence: seq,
                stepNumber: num
            ))
            seq += 1
        }

        // Builds and subagents already have dedicated timeline rows.
        let structuredIDs = Set(builds.map(\.id) + (message.subagents ?? []).map(\.id))
        for act in message.activities where !structuredIDs.contains(act.id) {
            let eid = "step:\(act.id)"
            guard !seen.contains(eid) else { continue }
            seen.insert(eid)
            let anchor = act.finishedAt ?? act.startedAt ?? message.createdAt ?? 0
            let dur: Double? = (act.startedAt != nil && act.finishedAt != nil)
                ? max(0, act.finishedAt! - act.startedAt!) : nil
            events.append(CantripTurnActivityEvent(
                id: eid,
                kind: "step",
                title: act.title,
                detail: act.input,
                state: act.state,
                startedAt: act.startedAt,
                finishedAt: act.finishedAt,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: dur,
                toolName: act.toolName,
                logText: act.output,
                activityID: act.id
            ))
            seq += 1
        }

        // Backfill subagents.
        for sub in message.subagents ?? [] {
            let eid = "subagent:\(sub.id)"
            guard !seen.contains(eid) else { continue }
            seen.insert(eid)
            let anchor = sub.finishedAt ?? sub.startedAt ?? message.createdAt ?? 0
            let dur: Double? = (sub.startedAt != nil && sub.finishedAt != nil)
                ? max(0, sub.finishedAt! - sub.startedAt!) : nil
            events.append(CantripTurnActivityEvent(
                id: eid,
                kind: "subagent",
                title: sub.name.isEmpty ? sub.agentType : sub.name,
                detail: sub.summary.isEmpty ? sub.latestMessage : sub.summary,
                state: sub.status.isLive ? "running" : (sub.status == .failed ? "failed" : "completed"),
                startedAt: sub.startedAt,
                finishedAt: sub.finishedAt,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: dur,
                activityID: sub.id
            ))
            seq += 1
        }

        // Merge folded consultations (ensuring fullOutput & completion order are preserved).
        for card in foldedConsultations {
            let eid = "consult:\(card.delegationID)"
            let name = card.tabTitle.isEmpty ? "Specialist Agent" : card.tabTitle
            let end = (card.state != .working && card.state != .needsInput) ? (card.finishedAt ?? card.updatedAt) : nil
            if let existingIdx = events.firstIndex(where: { $0.id == eid }) {
                if (events[existingIdx].fullOutput ?? "").isEmpty, !card.formattedOutput.isEmpty {
                    events[existingIdx].fullOutput = card.formattedOutput
                }
                continue
            }
            seen.insert(eid)
            let dur: Double? = (card.startedAt != nil && end != nil) ? max(0, end! - card.startedAt!) : nil
            events.append(CantripTurnActivityEvent(
                id: eid,
                kind: "consultation",
                title: card.isAsk ? "Consulted @\(name)" : name,
                detail: card.summary.trimmingCharacters(in: .whitespacesAndNewlines),
                state: card.state.rawValue,
                startedAt: card.startedAt,
                finishedAt: end,
                timelineAt: end ?? card.startedAt ?? message.createdAt ?? 0,
                sequence: seq,
                durationSeconds: dur,
                agentName: name,
                agentAccent: card.agentAccent,
                delegationID: card.delegationID,
                tabID: card.tabID,
                isAsk: card.isAsk,
                fullOutput: card.formattedOutput.isEmpty ? nil : card.formattedOutput
            ))
            seq += 1
        }

        events.sort { lhs, rhs in
            if lhs.timelineAt != rhs.timelineAt { return lhs.timelineAt < rhs.timelineAt }
            return lhs.sequence < rhs.sequence
        }

        let fold = isLocalPrivate ? nil : CantripWorkFold.make(text: message.presentedText, work: message.work, streaming: streaming)
        let title = (message.author?.isEmpty == false) ? message.author! : "Cantrip"
        let actMap = Dictionary(message.activities.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        return CantripTurnActivityModel(
            messageID: message.id,
            sessionID: sessionID,
            turnTitle: title,
            createdAt: message.createdAt,
            completedAt: message.completedAt,
            isStreaming: streaming,
            timeline: events,
            builds: builds,
            notesText: fold?.notes,
            noteCount: fold?.work.notes ?? 0,
            reasoningBytes: message.reasoningBytes,
            activitiesByID: actMap
        )
    }

    /// Standalone fallback for an unattached `isAsk` handoff card with no adjacent assistant turn.
    static func standaloneConsultation(
        messageID: String,
        sessionID: String?,
        result: CantripRemoteHandoffResult
    ) -> CantripTurnActivityModel {
        let name = result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle
        let end = (result.state != .working && result.state != .needsInput) ? (result.finishedAt ?? result.updatedAt) : nil
        let dur: Double? = (result.startedAt != nil && end != nil) ? max(0, end! - result.startedAt!) : nil
        let event = CantripTurnActivityEvent(
            id: "consult:\(result.delegationID)",
            kind: "consultation",
            title: result.isAsk ? "Consulted @\(name)" : name,
            detail: result.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            state: result.state.rawValue,
            startedAt: result.startedAt,
            finishedAt: end,
            timelineAt: end ?? result.startedAt ?? 0,
            sequence: 1,
            durationSeconds: dur,
            agentName: name,
            agentAccent: result.agentAccent,
            delegationID: result.delegationID,
            tabID: result.tabID,
            isAsk: result.isAsk,
            fullOutput: result.formattedOutput.isEmpty ? nil : result.formattedOutput
        )
        return CantripTurnActivityModel(
            messageID: messageID,
            sessionID: sessionID,
            turnTitle: "@\(name)",
            createdAt: result.startedAt,
            completedAt: end,
            isStreaming: result.state == .working,
            timeline: [event],
            builds: [],
            notesText: nil,
            noteCount: 0,
            reasoningBytes: nil,
            activitiesByID: [:]
        )
    }

    func summarySegments(now: Date) -> [(text: String, tone: SummaryTone)] {
        var parts: [(String, SummaryTone)] = []

        if isStreaming, let latest = timeline.last,
           ["step", "subagent", "reasoning"].contains(latest.kind), !latest.title.isEmpty {
            parts.append((latest.title, latest.state == "failed" ? .danger : .muted))
        }

        if let latest = latestBuildEvent {
            let dur = CantripActivityTimeFormat.liveDuration(startedAt: latest.startedAt, finishedAt: latest.finishedAt, now: now)
            let label = [latest.title, dur].compactMap { $0 }.joined(separator: " ")
            let tone: SummaryTone = latest.state == "failed" ? .danger : (latest.isActive ? .active : .muted)
            parts.append((label, tone))
        }

        if !consultationEvents.isEmpty {
            let done = consultationEvents.filter { !$0.isActive }.count
            let active = consultationEvents.filter(\.isActive).count
            if done > 0 && active > 0 {
                parts.append(("\(done) \(done == 1 ? "consult" : "consults") done", .muted))
                parts.append(("\(active) working", .warning))
            } else if active > 0 {
                parts.append(("\(active) \(active == 1 ? "consult" : "consults") working", .warning))
            } else {
                parts.append(("\(done) \(done == 1 ? "consult" : "consults")", .muted))
            }
        }

        let toolCount = timeline.filter { $0.kind == "step" || $0.kind == "subagent" }.count
        let reasoningCount = timeline.filter { $0.kind == "reasoning" }.count
        if toolCount > 0 {
            parts.append(("\(toolCount) \(toolCount == 1 ? "step" : "steps")", .muted))
        } else if reasoningCount > 0 && parts.isEmpty {
            if isRunning, let latestReasoning = timeline.last(where: { $0.kind == "reasoning" }) {
                parts.append((latestReasoning.title, .muted))
            } else {
                parts.append(("\(reasoningCount) \(reasoningCount == 1 ? "step" : "steps")", .muted))
            }
        }

        if parts.isEmpty && noteCount > 0 {
            parts.append(("\(noteCount) \(noteCount == 1 ? "note" : "notes")", .muted))
        }

        if !isRunning {
            if let start = createdAt, let end = completedAt ?? timeline.compactMap(\.finishedAt).max(),
               end - start >= 1,
               let dur = CantripActivityTimeFormat.duration(end - start) {
                parts.append((dur, .muted))
            }
            if let ts = CantripActivityTimeFormat.clock(completedAt ?? timeline.map(\.timelineAt).filter({ $0 > 0 }).max() ?? createdAt) {
                parts.append((ts, .muted))
            }
        } else if let start = createdAt ?? timeline.compactMap(\.startedAt).filter({ $0 > 0 }).min(),
                  latestBuildEvent == nil,
                  let live = CantripActivityTimeFormat.liveDuration(startedAt: start, finishedAt: nil, now: now) {
            parts.append((live, .muted))
        }

        return parts
    }
}

// MARK: - Option 1 Single Quiet Activity Strip (Cantrip Chat)

struct CantripTurnActivityStrip: View {
    let model: CantripTurnActivityModel
    var isSelected: Bool = false
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var minStripHeight: CGFloat {
        #if os(macOS)
        return 42
        #else
        return 48
        #endif
    }

    private var surfaceFill: Color {
        if colorScheme == .dark {
            return isSelected ? Color(red: 0.145, green: 0.165, blue: 0.215) : Color(red: 0.105, green: 0.118, blue: 0.148)
        }
        return isSelected ? Color.black.opacity(0.065) : Color.black.opacity(0.038)
    }

    private var borderStroke: Color {
        if isSelected {
            return CantripHomeTheme.accentSky.opacity(0.55)
        }
        return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.10)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: model.isRunning ? 1 : 60)) { context in
            let segments = model.summarySegments(now: context.date)
            Button(action: onOpen) {
                VStack(spacing: 0) {
                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    statusGlyph
                                    Text("Activity")
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer(minLength: 4)
                                    trailingCountAndChevron
                                }
                                if !segments.isEmpty {
                                    Text(segments.map(\.text).joined(separator: " · "))
                                        .font(.footnote)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                        } else {
                            HStack(spacing: 8) {
                                statusGlyph
                                Text("Activity")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .fixedSize()
                                if !segments.isEmpty {
                                    Text("·")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.tertiary)
                                    summaryRow(segments)
                                        .frame(minWidth: 0, alignment: .leading)
                                        .layoutPriority(1)
                                }
                                Spacer(minLength: 6)
                                trailingCountAndChevron
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: minStripHeight)
                        }
                    }
                    .contentShape(Rectangle())

                    if model.isRunning {
                        progressHairline
                    }
                }
                .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(borderStroke, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel(segments))
            .accessibilityHint("Opens Activity Inspector")
            .accessibilityIdentifier("cantrip.activity.strip.\(model.messageID)")
        }
    }

    private func summaryAttributedString(_ segments: [(text: String, tone: CantripTurnActivityModel.SummaryTone)]) -> AttributedString {
        var result = AttributedString()
        for (idx, seg) in segments.enumerated() {
            if idx > 0 {
                var sep = AttributedString(" · ")
                sep.foregroundColor = .secondary.opacity(0.65)
                result.append(sep)
            }
            var piece = AttributedString(seg.text)
            piece.foregroundColor = color(for: seg.tone)
            piece.font = .system(size: 12.5, weight: seg.tone == .muted ? .regular : .medium).monospacedDigit()
            result.append(piece)
        }
        return result
    }

    private func summaryRow(_ segments: [(text: String, tone: CantripTurnActivityModel.SummaryTone)]) -> some View {
        Text(summaryAttributedString(segments))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var trailingCountAndChevron: some View {
        HStack(spacing: 4) {
            if model.totalItemCount > 0 {
                #if os(macOS)
                Text("\(model.totalItemCount) \(model.totalItemCount == 1 ? "item" : "items")")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                #else
                Text("\(model.totalItemCount)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                #endif
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
    }

    private func semanticGreen() -> Color {
        colorScheme == .dark ? Color(red: 0.24, green: 0.86, blue: 0.56) : Color(red: 0.05, green: 0.48, blue: 0.24)
    }

    private func semanticAmber() -> Color {
        colorScheme == .dark ? Color(red: 0.99, green: 0.76, blue: 0.22) : Color(red: 0.60, green: 0.34, blue: 0.0)
    }

    private func semanticRed() -> Color {
        colorScheme == .dark ? Color(red: 1.0, green: 0.42, blue: 0.42) : Color(red: 0.76, green: 0.11, blue: 0.11)
    }

    private func semanticBlue() -> Color {
        colorScheme == .dark ? Color(red: 0.38, green: 0.66, blue: 0.99) : Color(red: 0.04, green: 0.37, blue: 0.83)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if model.isRunning {
            ProgressView()
                .controlSize(.small)
                #if os(macOS)
                .scaleEffect(0.72)
                #endif
                .tint(semanticBlue())
                .frame(width: 16, height: 16)
        } else if model.needsInput {
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(semanticAmber())
        } else if model.hasUnresolvedFailure {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(semanticRed())
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(semanticGreen())
        }
    }

    private var progressHairline: some View {
        GeometryReader { geo in
            let safeWidth = (geo.size.width.isFinite && geo.size.width > 0) ? geo.size.width : 0
            let rawFrac = model.progressFraction ?? 0.56
            let fraction = rawFrac.isFinite ? max(0.20, min(1.0, rawFrac)) : 0.56
            ZStack(alignment: .leading) {
                Rectangle().fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.06))
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [semanticBlue(), semanticGreen()],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: safeWidth * fraction)
            }
        }
        .frame(height: 2)
    }

    private func color(for tone: CantripTurnActivityModel.SummaryTone) -> Color {
        switch tone {
        case .muted: return .secondary
        case .active: return semanticBlue()
        case .warning: return semanticAmber()
        case .danger: return semanticRed()
        }
    }

    private func accessibilityLabel(_ segments: [(text: String, tone: CantripTurnActivityModel.SummaryTone)]) -> String {
        let joined = segments.map(\.text).joined(separator: ", ")
        let state = model.isRunning ? "Running" : (model.hasUnresolvedFailure ? "Failed" : "Completed")
        return joined.isEmpty ? "Activity, \(state)" : "Activity, \(state): \(joined)"
    }
}

// MARK: - Inspector -> Activity Segment View

enum CantripActivityInspectorFilter: String, CaseIterable, Identifiable {
    case timeline
    case builds
    case agents
    case steps

    var id: String { rawValue }
    var title: String {
        switch self {
        case .timeline: return "All"
        case .builds: return "Builds"
        case .agents: return "Agents"
        case .steps: return "Steps"
        }
    }
}

struct CantripActivityInspectorSegmentView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Binding var selectedMessageID: String?
    let onOpenTab: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filter: CantripActivityInspectorFilter = .timeline
    @State private var showFullDetails = true
    @State private var expandedIDs: Set<String> = []
    @State private var collapsedIDs: Set<String> = []
    @State private var showResolvedFailures = false
    @State private var loadedReasoningByMsg: [String: [CantripRemoteReasoningStep]] = [:]
    @State private var loadingReasoningMsgID: String? = nil
    @State private var loadedStepOutputByKey: [String: (input: String?, output: String?)] = [:]
    @State private var loadingStepKeys: Set<String> = []
    @State private var queuedSteps: [(sessionID: String, messageID: String, id: String, key: String, bytes: Int)] = []
    @State private var readingEvent: CantripTurnActivityEvent? = nil
    @State private var copiedReasoningEventID: String? = nil
    @State private var reasoningCoalescer = CantripReasoningRefreshCoalescer()
    @State private var stepBatchTask: Task<Void, Never>? = nil

    private var session: CantripRemoteSession? {
        remote.selectedSession
    }

    private var activityTurns: [CantripTurnActivityModel] {
        guard let session else { return [] }
        let transcript = session.transcript
        let folded = CantripTurnActivityModel.foldConsultations(in: transcript)
        let liveReplyID = session.liveReplyID
        var list: [CantripTurnActivityModel] = []
        for msg in transcript {
            if msg.isAssistantReply {
                let model = CantripTurnActivityModel.make(
                    message: msg,
                    sessionID: session.id,
                    foldedConsultations: folded.byOwner[msg.id] ?? [],
                    streaming: msg.id == liveReplyID,
                    isLocalPrivate: session.isLocalPrivate == true || msg.isLocalPrivate == true
                )
                if model.hasActivity { list.append(model) }
            } else if msg.isHandoffResult, let result = msg.handoffResult, result.isAsk, !folded.foldedIDs.contains(msg.id) {
                list.append(CantripTurnActivityModel.standaloneConsultation(
                    messageID: msg.id,
                    sessionID: session.id,
                    result: result
                ))
            }
        }
        return list
    }

    private var activeIndex: Int? {
        guard !activityTurns.isEmpty else { return nil }
        if let target = selectedMessageID,
           let idx = activityTurns.firstIndex(where: { $0.messageID == target }) {
            return idx
        }
        return activityTurns.indices.last
    }

    private var activeModel: CantripTurnActivityModel? {
        activeIndex.map { activityTurns[$0] }
    }

    private var cardSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.035)
    }

    private var cardBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.11)
    }

    private var minTouchDimension: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 26
        #endif
    }

    private var semanticGreen: Color {
        colorScheme == .dark ? Color(red: 0.24, green: 0.86, blue: 0.56) : Color(red: 0.05, green: 0.48, blue: 0.24)
    }

    private var semanticAmber: Color {
        colorScheme == .dark ? Color(red: 0.99, green: 0.76, blue: 0.22) : Color(red: 0.60, green: 0.34, blue: 0.0)
    }

    private var semanticRed: Color {
        colorScheme == .dark ? Color(red: 1.0, green: 0.42, blue: 0.42) : Color(red: 0.76, green: 0.11, blue: 0.11)
    }

    private var semanticLinkBlue: Color {
        colorScheme == .dark ? Color(red: 0.42, green: 0.70, blue: 1.0) : Color(red: 0.04, green: 0.37, blue: 0.83)
    }

    var body: some View {
        // Opens on the turn's newest step, follows new steps while it streams, and offers
        // "Jump to latest" once the user scrolls up.
        CantripFollowingScrollView(resetKey: activeModel?.messageID ?? "", accessibilityPrefix: "inspector.activity") {
            VStack(alignment: .leading, spacing: 12) {
                if let model = activeModel, let idx = activeIndex {
                    turnHeader(model: model, index: idx, total: activityTurns.count)
                    filterPills(model: model)
                    switch filter {
                    case .timeline:
                        timelineList(model: model)
                    case .builds:
                        buildsList(model: model)
                    case .agents:
                        groupedAgentsList(model: model)
                    case .steps:
                        stepsList(model: model)
                    }
                } else {
                    emptyState
                }
            }
            .padding(14)
        }
        .accessibilityIdentifier("inspector.activity")
        .onAppear {
            if showFullDetails, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onChange(of: activeModel?.messageID) { _, _ in
            if showFullDetails, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onChange(of: activeModel?.timeline.count) { _, _ in
            if showFullDetails, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onChange(of: activeModel?.reasoningBytes) { _, _ in
            if showFullDetails, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onChange(of: activeModel?.isStreaming) { _, _ in
            if showFullDetails, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onChange(of: showFullDetails) { _, full in
            if full, let model = activeModel {
                scheduleFullDetailsLoad(for: model)
            }
        }
        .onDisappear {
            reasoningCoalescer.cancelAll()
            stepBatchTask?.cancel()
            stepBatchTask = nil
            queuedSteps.removeAll()
            loadingStepKeys.removeAll()
        }
        .sheet(item: $readingEvent) { event in
            CantripActivityTranscriptSheet(
                event: event,
                onOpenTab: event.isAsk == true ? nil : event.tabID.map { id in { onOpenTab(id) } }
            )
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("No turn activity yet", systemImage: "clock.arrow.circlepath")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("Tap any turn’s Activity or Reasoning strip to inspect its chronological reasoning, tool steps, diffs, subagents, build logs, and consultations here.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func turnHeader(model: CantripTurnActivityModel, index: Int, total: Int) -> some View {
        let titleBlock = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(model.turnTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let ts = CantripActivityTimeFormat.clock(model.createdAt) {
                    Text(ts)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            HStack(spacing: 6) {
                if model.isRunning {
                    Text("Working")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(semanticAmber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(semanticAmber.opacity(0.14), in: Capsule())
                }
                if total > 1 {
                    Text("Turn \(index + 1) of \(total)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        let controlsBlock = HStack(spacing: 4) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    showFullDetails.toggle()
                    collapsedIDs.removeAll()
                    expandedIDs.removeAll()
                }
            } label: {
                Text(showFullDetails ? "Compact" : "Full details")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(semanticLinkBlue)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(cardSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(cardBorder, lineWidth: 1))
                    .frame(minHeight: minTouchDimension)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showFullDetails ? "Switch to compact step summaries" : "Expand all full reasoning and step details")
            if total > 1 {
                HStack(spacing: 2) {
                    Button {
                        if index > 0 { selectedMessageID = activityTurns[index - 1].messageID }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(cardSurface, in: Circle())
                            .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(index == 0)
                    .accessibilityLabel("Previous turn activity")

                    Button {
                        if index + 1 < total { selectedMessageID = activityTurns[index + 1].messageID }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(cardSurface, in: Circle())
                            .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(index + 1 >= total)
                    .accessibilityLabel("Next turn activity")

                    if index + 1 < total {
                        Button {
                            selectedMessageID = activityTurns.last?.messageID
                        } label: {
                            Text("Latest")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(semanticLinkBlue)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                titleBlock
                Spacer(minLength: 4)
                controlsBlock
            }
            VStack(alignment: .leading, spacing: 6) {
                titleBlock
                controlsBlock
            }
        }
    }

    private func filterPills(model: CantripTurnActivityModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(CantripActivityInspectorFilter.allCases) { item in
                    let count = filterCount(item, in: model)
                    let active = filter == item
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) { filter = item }
                    } label: {
                        Text(count > 0 ? "\(item.title) (\(count))" : item.title)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .monospacedDigit()
                            .foregroundStyle(active ? .primary : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                active
                                    ? (colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.09))
                                    : cardSurface,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(active ? semanticLinkBlue.opacity(0.55) : cardBorder, lineWidth: 1)
                            )
                            .frame(minHeight: minTouchDimension)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("inspector.activity.filter.\(item.rawValue)")
                }
            }
        }
    }

    /// Continuous chronological timeline merging any lazy-fetched reasoning steps not yet present in `model.timeline`.
    private func resolvedTimeline(for model: CantripTurnActivityModel) -> [CantripTurnActivityEvent] {
        var events = model.timeline
        if let loaded = loadedReasoningByMsg[model.messageID], !loaded.isEmpty {
            var existingByID = Dictionary(events.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            var nextSeq = (events.map(\.sequence).max() ?? 0) + 1
            for (idx, step) in loaded.enumerated() {
                let num = step.number ?? (idx + 1)
                let eid = "reasoning:\(num)"
                if let pos = existingByID[eid] {
                    if (events[pos].detail ?? "").isEmpty, !step.text.isEmpty {
                        events[pos].detail = step.text
                    }
                } else {
                    let ts = step.timestamp ?? model.createdAt ?? 0
                    let synthesized = CantripTurnActivityEvent(
                        id: eid,
                        kind: "reasoning",
                        title: step.title.isEmpty ? "Reasoning \(num)" : step.title,
                        detail: step.text.isEmpty ? nil : step.text,
                        state: model.isStreaming && idx == loaded.count - 1 ? "running" : "completed",
                        startedAt: step.timestamp,
                        finishedAt: step.timestamp,
                        timelineAt: ts,
                        sequence: nextSeq,
                        stepNumber: num
                    )
                    nextSeq += 1
                    existingByID[eid] = events.count
                    events.append(synthesized)
                }
            }
            events.sort { lhs, rhs in
                if lhs.timelineAt != rhs.timelineAt { return lhs.timelineAt < rhs.timelineAt }
                return lhs.sequence < rhs.sequence
            }
        }
        return events
    }

    private func filterCount(_ item: CantripActivityInspectorFilter, in model: CantripTurnActivityModel) -> Int {
        let merged = resolvedTimeline(for: model)
        switch item {
        case .timeline: return max(0, merged.count - model.resolvedEarlierFailedBuilds.count)
        case .builds: return model.buildEvents.count
        case .agents: return model.consultationEvents.count
        case .steps: return merged.filter { $0.kind == "step" || $0.kind == "subagent" || $0.kind == "reasoning" || $0.kind == "note" }.count
        }
    }

    @ViewBuilder
    private func timelineList(model: CantripTurnActivityModel) -> some View {
        let hiddenResolvedIDs = Set(model.resolvedEarlierFailedBuilds.map(\.id))
        let visibleEvents = resolvedTimeline(for: model).filter { !hiddenResolvedIDs.contains($0.id) }

        if visibleEvents.isEmpty && (model.notesText ?? "").isEmpty {
            if loadingReasoningMsgID == model.messageID || (model.reasoningBytes ?? 0) > 0 {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading reasoning & activity…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No activity entries recorded for this turn yet.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(visibleEvents) { event in
                    eventCard(event, in: model)
                    if event.id == model.latestBuildEvent?.id, !model.resolvedEarlierFailedBuilds.isEmpty {
                        resolvedFailuresRow(model.resolvedEarlierFailedBuilds, in: model)
                    }
                }
            }
        }

        if let notes = model.notesText, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DisclosureGroup("Progress notes") {
                ReplyCheckpointStack(text: notes) { part, _ in
                    Markdown(part)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(11)
            .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
        }
    }

    @ViewBuilder
    private func buildsList(model: CantripTurnActivityModel) -> some View {
        if model.buildEvents.isEmpty {
            Text("No builds or test runs in this turn.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            let hiddenResolved = Set(model.resolvedEarlierFailedBuilds.map(\.id))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.buildEvents.reversed().filter { !hiddenResolved.contains($0.id) }) { event in
                    eventCard(event, in: model)
                }
                if !model.resolvedEarlierFailedBuilds.isEmpty {
                    resolvedFailuresRow(model.resolvedEarlierFailedBuilds, in: model)
                }
            }
        }
    }

    @ViewBuilder
    private func groupedAgentsList(model: CantripTurnActivityModel) -> some View {
        if model.consultationEvents.isEmpty {
            Text("No agent consultations in this turn.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            let grouped = Dictionary(grouping: model.consultationEvents) { $0.agentName ?? $0.title }
            let orderedNames = grouped.keys.sorted { a, b in
                let la = grouped[a]?.map(\.timelineAt).max() ?? 0
                let lb = grouped[b]?.map(\.timelineAt).max() ?? 0
                return la > lb
            }
            TimelineView(.periodic(from: .now, by: model.isRunning ? 1 : 60)) { context in
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(orderedNames, id: \.self) { name in
                        let runs = (grouped[name] ?? []).sorted { $0.timelineAt > $1.timelineAt }
                        let latest = runs.first
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                statusGlyph(state: latest?.state ?? "completed", kind: "consultation")
                                Text("@\(name)")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let latest {
                                    statusPill(for: latest, now: context.date)
                                }
                            }
                            if let prompt = latest?.detail, !prompt.isEmpty {
                                Text(prompt)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Divider().overlay(cardBorder)
                            ForEach(Array(runs.enumerated()), id: \.element.id) { idx, run in
                                let runNum = runs.count - idx
                                HStack(spacing: 6) {
                                    statusGlyph(state: run.state, kind: "consultation")
                                    Text("Run \(runNum)")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    if let ts = CantripActivityTimeFormat.clock(run.finishedAt ?? run.startedAt) {
                                        Text("· \(ts)")
                                            .font(.system(size: 11.5))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }
                                    if let dur = CantripActivityTimeFormat.liveDuration(startedAt: run.startedAt, finishedAt: run.finishedAt, now: context.date) {
                                        Text("(\(dur))")
                                            .font(.system(size: 11.5))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer(minLength: 4)
                                    if !(run.fullOutput ?? run.detail ?? "").isEmpty, !run.isActive {
                                        Button("Read ›") { readingEvent = run }
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(CantripHomeTheme.accentSky)
                                            .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(11)
                        .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepsList(model: CantripTurnActivityModel) -> some View {
        let steps = resolvedTimeline(for: model).filter {
            $0.kind == "step" || $0.kind == "subagent" || $0.kind == "reasoning" || $0.kind == "note"
        }
        if steps.isEmpty {
            Text("No reasoning or tool steps recorded yet.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps) { event in
                    eventCard(event, in: model)
                }
            }
        }
    }

    private func resolvedFailuresRow(_ failed: [CantripTurnActivityEvent], in model: CantripTurnActivityModel) -> some View {
        DisclosureGroup(isExpanded: $showResolvedFailures) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(failed) { item in
                    eventCard(item, in: model)
                }
            }
            .padding(.top, 8)
        } label: {
            Text("\(failed.count) earlier failed \(failed.count == 1 ? "attempt" : "attempts") (resolved)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .tint(.secondary)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    private func isEventExpanded(_ event: CantripTurnActivityEvent) -> Bool {
        // A tool step's raw input/output stays behind its own "Details" even in Full details.
        if showFullDetails, !CantripStepDetailPolicy.collapsesByDefault(kind: event.kind) {
            return !collapsedIDs.contains(event.id)
        }
        return expandedIDs.contains(event.id)
    }

    private func eventCard(_ event: CantripTurnActivityEvent, in model: CantripTurnActivityModel) -> some View {
        let isOpen = isEventExpanded(event)
        let resolvedDetail = detailText(for: event, in: model)
        let resolvedLog = logText(for: event, in: model)
        let canLoadReasoning = event.kind == "reasoning" && model.reasoningBytes != nil && resolvedDetail == nil
        let stepKey = "\(model.messageID):\(event.activityID ?? "")"
        let canLoadStep = (event.kind == "step" || event.kind == "build") && event.activityID != nil
            && (event.detailBytes != nil || model.activitiesByID[event.activityID ?? ""]?.detailBytes != nil)
            && loadedStepOutputByKey[stepKey] == nil
        let hasBody = !(resolvedDetail ?? "").isEmpty || !(resolvedLog ?? "").isEmpty || canLoadReasoning || canLoadStep

        let showsPill = event.kind == "build" || event.kind == "consultation" || event.isActive
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                statusGlyph(state: event.state, kind: event.kind)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(event.title)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 4)
                            if showsPill {
                                liveStatusPill(for: event)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.title)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(isOpen ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                            if showsPill {
                                liveStatusPill(for: event)
                            }
                        }
                    }
                    HStack(spacing: 5) {
                        Text(kindLabel(event.kind))
                        if let ts = CantripActivityTimeFormat.clock(event.finishedAt ?? event.startedAt ?? (event.timelineAt > 0 ? event.timelineAt : nil)) {
                            Text("· \(ts)").monospacedDigit()
                        }
                        if let start = event.startedAt,
                           event.isActive || ((event.finishedAt ?? start) - start >= 1) {
                            CantripLiveElapsedText(
                                startedAt: start,
                                finishedAt: event.finishedAt,
                                isActive: event.isActive,
                                prefix: "· "
                            )
                        }
                        if let code = event.exitCode, event.state == "failed" {
                            Text("· exit \(code)").monospacedDigit().foregroundStyle(semanticRed)
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                    if !isOpen, event.kind == "consultation", let prompt = event.detail, !prompt.isEmpty {
                        Text(prompt)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }

            if event.kind == "consultation", !(event.fullOutput ?? event.detail ?? "").isEmpty, !event.isActive {
                HStack {
                    Spacer()
                    Button {
                        readingEvent = event
                    } label: {
                        Text("Read ›")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(semanticLinkBlue)
                            .padding(.horizontal, 8)
                            .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } else if hasBody {
                HStack(spacing: 8) {
                    Spacer()
                    if event.kind == "reasoning", let text = resolvedDetail, !text.isEmpty {
                        Button {
                            copyReasoningText(text, eventID: event.id)
                        } label: {
                            Text(copiedReasoningEventID == event.id ? "Copied" : "Copy")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    CantripFollowLayoutButton {
                        toggleEvent(event, in: model, needsReasoning: canLoadReasoning, needsStep: canLoadStep)
                    } label: {
                        let label: String = {
                            if event.kind == "build" { return isOpen ? "Hide logs" : "Logs ›" }
                            return isOpen ? "Hide" : "Details ›"
                        }()
                        Text(label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(semanticLinkBlue)
                            .padding(.horizontal, 8)
                            .frame(minWidth: minTouchDimension, minHeight: minTouchDimension)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("inspector.activity.step.\(event.id)")
                }
            }

            if !isOpen, event.state == "failed", CantripStepDetailPolicy.collapsesByDefault(kind: event.kind),
               let summary = CantripStepDetailPolicy.errorSummary(resolvedLog, event.fullOutput) {
                Text(summary)
                    .font(.system(size: 11.5).monospaced())
                    .foregroundStyle(semanticRed)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityLabel("Error: \(summary)")
            }

            if isOpen {
                if loadingReasoningMsgID == model.messageID && event.kind == "reasoning" && resolvedDetail == nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading reasoning…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if loadingStepKeys.contains(stepKey) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading step details…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let detail = resolvedDetail, !detail.isEmpty {
                    if event.kind == "reasoning" {
                        CantripReasoningBodyText(
                            rawText: detail,
                            preRendered: nil,
                            font: .system(size: 12.5),
                            lineSpacing: 3,
                            color: .primary.opacity(colorScheme == .dark ? 0.90 : 0.88)
                        )
                    } else if event.kind == "step" || event.kind == "build" {
                        CantripDiffCodeBlockView(text: detail, label: "Input", collapsedMaxHeight: 160)
                            .equatable()
                    } else {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let log = resolvedLog, !log.isEmpty {
                    CantripDiffCodeBlockView(
                        text: log,
                        label: event.kind == "build" ? "Log" : "Output",
                        collapsedMaxHeight: 220
                    )
                    .equatable()
                }
            }
        }
        .padding(11)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(cardBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func liveStatusPill(for event: CantripTurnActivityEvent) -> some View {
        if event.isActive {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                statusPill(for: event, now: context.date)
            }
        } else {
            statusPill(for: event, now: Date())
        }
    }

    private func toggleEvent(_ event: CantripTurnActivityEvent, in model: CantripTurnActivityModel, needsReasoning: Bool, needsStep: Bool) {
        if showFullDetails, !CantripStepDetailPolicy.collapsesByDefault(kind: event.kind) {
            if collapsedIDs.contains(event.id) {
                collapsedIDs.remove(event.id)
            } else {
                collapsedIDs.insert(event.id)
                return
            }
        } else {
            if expandedIDs.contains(event.id) {
                expandedIDs.remove(event.id)
                return
            }
            expandedIDs.insert(event.id)
        }
        if needsReasoning {
            scheduleReasoningLoad(for: model, force: true)
        }
        if needsStep, let sessionID = model.sessionID, let actID = event.activityID {
            let key = "\(model.messageID):\(actID)"
            let bytes = event.detailBytes ?? model.activitiesByID[actID]?.detailBytes ?? 0
            loadingStepKeys.insert(key)
            Task {
                defer { loadingStepKeys.remove(key) }
                if let loaded = try? await remote.stepDetails(CantripRemoteStepRef(sessionID: sessionID, messageID: model.messageID, stepID: actID, bytes: bytes)) {
                    loadedStepOutputByKey[key] = (loaded.input, loaded.output)
                }
            }
        }
    }

    @MainActor
    private func scheduleFullDetailsLoad(for model: CantripTurnActivityModel) {
        if (model.reasoningBytes ?? 0) > 0,
           loadedReasoningByMsg[model.messageID] == nil || model.isStreaming {
            scheduleReasoningLoad(for: model, force: loadedReasoningByMsg[model.messageID] == nil)
        }
        guard let sessionID = model.sessionID else { return }
        let alreadyQueued = Set(queuedSteps.map(\.key))
        let pending: [(sessionID: String, messageID: String, id: String, key: String, bytes: Int)] = model.timeline.compactMap { ev in
            // Tool input/output loads when its step is opened (toggleEvent); prefetch only failed
            // steps, whose one-line error summary shows while collapsed.
            guard (ev.kind == "step" || ev.kind == "build"),
                  !ev.isActive,
                  ev.state == "failed" || expandedIDs.contains(ev.id),
                  let actID = ev.activityID else { return nil }
            let key = "\(model.messageID):\(actID)"
            guard loadedStepOutputByKey[key] == nil,
                  !loadingStepKeys.contains(key),
                  !alreadyQueued.contains(key) else { return nil }
            let bytes = ev.detailBytes ?? model.activitiesByID[actID]?.detailBytes ?? 0
            guard bytes > 0 else { return nil }
            return (sessionID: sessionID, messageID: model.messageID, id: actID, key: key, bytes: bytes)
        }
        guard !pending.isEmpty else { return }
        queuedSteps.append(contentsOf: pending)
        if stepBatchTask == nil {
            stepBatchTask = Task {
                defer {
                    stepBatchTask = nil
                    loadingStepKeys.removeAll()
                }
                while !Task.isCancelled && !queuedSteps.isEmpty {
                    let batchCount = min(4, queuedSteps.count)
                    let slice = Array(queuedSteps.prefix(batchCount))
                    queuedSteps.removeFirst(batchCount)
                    for item in slice { loadingStepKeys.insert(item.key) }
                    await withTaskGroup(of: (String, (input: String?, output: String?)?).self) { group in
                        for item in slice {
                            let ref = CantripRemoteStepRef(sessionID: item.sessionID, messageID: item.messageID, stepID: item.id, bytes: item.bytes)
                            group.addTask { [remote] in
                                let loaded = try? await remote.stepDetails(ref)
                                return (item.key, loaded.map { ($0.input, $0.output) })
                            }
                        }
                        for await (key, details) in group {
                            loadingStepKeys.remove(key)
                            if let details {
                                loadedStepOutputByKey[key] = details
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func scheduleReasoningLoad(for model: CantripTurnActivityModel, force: Bool) {
        guard let sessionID = model.sessionID, (model.reasoningBytes ?? 0) > 0 else { return }
        let rev = "\(model.messageID)|\(model.isStreaming)|\(model.reasoningBytes ?? 0)|\(model.timeline.count)"
        reasoningCoalescer.schedule(
            messageID: model.messageID,
            revision: rev,
            force: force,
            minInterval: model.isStreaming ? .milliseconds(300) : .zero
        ) {
            loadingReasoningMsgID = model.messageID
            defer { if loadingReasoningMsgID == model.messageID { loadingReasoningMsgID = nil } }
            do {
                let steps = try await remote.reasoningSteps(sessionID: sessionID, messageID: model.messageID, live: model.isStreaming)
                _ = await CantripReasoningFormat.prepareRenderedSteps(steps)
                guard !Task.isCancelled else { return false }
                loadedReasoningByMsg[model.messageID] = steps
                return true
            } catch {
                return false
            }
        }
    }

    private func copyReasoningText(_ text: String, eventID: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        copiedReasoningEventID = eventID
    }

    private func detailText(for event: CantripTurnActivityEvent, in model: CantripTurnActivityModel) -> String? {
        if event.kind == "reasoning", let loaded = loadedReasoningByMsg[model.messageID] {
            if let num = event.stepNumber, let match = loaded.first(where: { $0.number == num }), !match.text.isEmpty {
                return match.text
            }
        }
        if event.kind == "step", let actID = event.activityID,
           let loaded = loadedStepOutputByKey["\(model.messageID):\(actID)"]?.input, !loaded.isEmpty {
            return loaded
        }
        return event.detail
    }

    private func logText(for event: CantripTurnActivityEvent, in model: CantripTurnActivityModel) -> String? {
        if (event.kind == "step" || event.kind == "build"), let actID = event.activityID,
           let loaded = loadedStepOutputByKey["\(model.messageID):\(actID)"]?.output, !loaded.isEmpty {
            return loaded
        }
        return event.logText
    }

    @ViewBuilder
    private func statusPill(for event: CantripTurnActivityEvent, now: Date) -> some View {
        let dur = CantripActivityTimeFormat.liveDuration(startedAt: event.startedAt, finishedAt: event.finishedAt, now: now)
        let (label, color): (String, Color) = {
            switch event.state {
            case "running", "working", "queued", "idle":
                return (dur ?? "Working", semanticAmber)
            case "needsInput":
                return ("Needs Input", semanticAmber)
            case "failed":
                return ([ "Failed", dur ].compactMap { $0 }.joined(separator: " · "), semanticRed)
            case "cancelled", "stopped":
                return ("Stopped", .secondary)
            default:
                let base = event.kind == "build" ? "Passed" : "Complete"
                return ([ base, dur ].compactMap { $0 }.joined(separator: " · "), semanticGreen)
            }
        }()
        Text(label)
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(colorScheme == .dark ? 0.14 : 0.11), in: Capsule())
    }

    @ViewBuilder
    private func statusGlyph(state: String, kind: String) -> some View {
        switch state {
        case "running", "working", "queued", "idle":
            ProgressView()
                .controlSize(.small)
                #if os(macOS)
                .scaleEffect(0.65)
                #endif
                .tint(semanticAmber)
                .frame(width: 14, height: 14)
        case "failed":
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(semanticRed)
        case "needsInput":
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(semanticAmber)
        case "cancelled", "stopped":
            Image(systemName: "stop.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        default:
            if kind == "reasoning" {
                Image(systemName: "brain")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(semanticGreen)
            }
        }
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "reasoning": return "Reasoning"
        case "step": return "Step"
        case "build": return "Build"
        case "consultation": return "Consult"
        case "subagent": return "Subagent"
        case "note": return "Note"
        default: return "Activity"
        }
    }
}

// MARK: - Full Consultation Transcript Sheet

struct CantripActivityTranscriptSheet: View {
    let event: CantripTurnActivityEvent
    var onOpenTab: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var markdownBody: String {
        let full = (event.fullOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? (event.detail ?? "") : full
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        if let ts = CantripActivityTimeFormat.clock(event.finishedAt ?? event.startedAt) {
                            Text("Finished \(ts)").monospacedDigit()
                        }
                        if let dur = CantripActivityTimeFormat.duration(event.durationSeconds) {
                            Text("· \(dur)").monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let prompt = event.detail, !prompt.isEmpty, prompt != markdownBody {
                        Text(prompt)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Divider()
                    }
                    Markdown(markdownBody)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .navigationTitle(event.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) {
                    Button(copied ? "Copied" : "Copy") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = markdownBody
                        #elseif canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(markdownBody, forType: .string)
                        #endif
                        copied = true
                    }
                    if let onOpenTab {
                        Button("Open Chat") {
                            dismiss()
                            onOpenTab()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 660, minHeight: 440, idealHeight: 580)
        #endif
    }
}
