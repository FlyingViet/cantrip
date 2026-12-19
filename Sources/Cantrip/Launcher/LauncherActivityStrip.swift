import SwiftUI
import AppKit

// MARK: - Formatting helpers (timestamps & durations)

enum LauncherActivityFormat {
    private static let clockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df
    }()

    static func clock(_ date: Date?) -> String? {
        guard let date else { return nil }
        return clockFormatter.string(from: date)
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

    static func liveDuration(startedAt: Date?, finishedAt: Date?, now: Date) -> String? {
        guard let startedAt else { return nil }
        let end = finishedAt ?? now
        return duration(max(0, end.timeIntervalSince(startedAt)))
    }
}

// MARK: - Folding & Turn Activity Summary (pure, deterministic)

struct LauncherTurnActivityModel: Equatable {
    let messageID: UUID
    let turnTitle: String
    let turnTimestamp: Date?
    let completedAt: Date?
    let isStreaming: Bool
    let timeline: [TurnActivityEvent]
    let notesText: String?
    let noteCount: Int

    var builds: [TurnActivityEvent] { timeline.filter { $0.kind == .build } }
    var consultations: [TurnActivityEvent] { timeline.filter { $0.kind == .consultation } }
    var steps: [TurnActivityEvent] { timeline.filter { $0.kind == .step || $0.kind == .subagent || $0.kind == .reasoning || $0.kind == .note } }

    var hasActivity: Bool {
        !timeline.isEmpty || (notesText != nil && !notesText!.isEmpty)
    }

    var activeCount: Int {
        timeline.filter(\.isActive).count
    }

    var isRunning: Bool {
        isStreaming || activeCount > 0
    }

    var latestBuild: TurnActivityEvent? {
        builds.last(where: \.isActive) ?? builds.last
    }

    var resolvedEarlierFailedBuilds: [TurnActivityEvent] {
        guard let latest = latestBuild, latest.state == "succeeded" else { return [] }
        return builds.filter { $0.id != latest.id && $0.state == "failed" }
    }

    var hasUnresolvedFailure: Bool {
        if let latest = latestBuild, latest.state == "failed" { return true }
        return consultations.contains { $0.state == "failed" }
    }

    var needsInput: Bool {
        consultations.contains { $0.state == "needsInput" }
    }

    var totalItemCount: Int {
        max(timeline.count - resolvedEarlierFailedBuilds.count, noteCount)
    }

    var progressFraction: Double? {
        guard isRunning else { return nil }
        if !builds.isEmpty {
            let done = builds.filter { !$0.isActive }.count
            if done > 0, done < builds.count {
                return Double(done) / Double(builds.count)
            }
        }
        if !consultations.isEmpty {
            let done = consultations.filter { !$0.isActive }.count
            if done > 0, done < consultations.count {
                return Double(done) / Double(consultations.count)
            }
        }
        return nil
    }

    /// Builds the folded consultation lookup mapping owning assistant message IDs to their `isAsk` cards.
    static func foldConsultations(in messages: [ChatMessage]) -> (byOwner: [UUID: [CantripHomeHandoffResult]], foldedIDs: Set<UUID>) {
        var byOwner: [UUID: [CantripHomeHandoffResult]] = [:]
        var foldedIDs: Set<UUID> = []
        let assistantIDs = Set(messages.filter { $0.role == .assistant }.map(\.id))

        for (index, msg) in messages.enumerated() {
            guard msg.role == .handoff, let result = msg.handoffResult, result.isAsk else { continue }
            var owner: UUID?
            if let explicit = msg.activityOwnerMessageID, assistantIDs.contains(explicit) {
                owner = explicit
            } else if let threadID = msg.threadID {
                owner = messages.last(where: { $0.role == .assistant && $0.threadID == threadID })?.id
            }
            if owner == nil {
                // Nearest preceding assistant message, else nearest following assistant message.
                owner = messages[..<index].last(where: { $0.role == .assistant })?.id
                    ?? messages[(index + 1)...].first(where: { $0.role == .assistant })?.id
            }
            if let owner {
                byOwner[owner, default: []].append(result)
                foldedIDs.insert(msg.id)
            }
        }
        return (byOwner, foldedIDs)
    }

    static func make(
        message: ChatMessage,
        foldedConsultations: [CantripHomeHandoffResult],
        streaming: Bool,
        localOnly: Bool
    ) -> LauncherTurnActivityModel {
        var events = message.orderedActivityTimeline
        var seenIDs = Set(events.map(\.id))
        var seq = (events.map(\.sequence).max() ?? 0) + 1

        // Merge any folded consultation messages not already in `activityTimeline` (e.g., older history).
        for card in foldedConsultations {
            let eid = "consult:\(card.delegationID.uuidString)"
            if let idx = events.firstIndex(where: { $0.id == eid }) {
                if events[idx].fullOutput == nil {
                    events[idx].fullOutput = TurnActivityEvent.clipped(card.fullOutput ?? card.detail, maxBytes: 16_384)
                }
                continue
            }
            seenIDs.insert(eid)
            let name = card.tabTitle.isEmpty ? "Specialist Agent" : card.tabTitle
            let end = (card.state != .working && card.state != .needsInput) ? (card.finishedAt ?? card.updatedAt) : nil
            events.append(TurnActivityEvent(
                id: eid,
                kind: .consultation,
                title: card.isAsk ? "Consulted @\(name)" : name,
                detail: card.summary.trimmingCharacters(in: .whitespacesAndNewlines),
                state: card.state.rawValue,
                startedAt: card.startedAt,
                finishedAt: end,
                timelineAt: end ?? card.startedAt,
                sequence: seq,
                durationSeconds: end.map { max(0, $0.timeIntervalSince(card.startedAt)) },
                agentName: name,
                agentAccent: card.agentAccent,
                delegationID: card.delegationID.uuidString,
                tabID: card.tabID.uuidString,
                isAsk: card.isAsk,
                fullOutput: TurnActivityEvent.clipped(card.fullOutput ?? card.detail, maxBytes: 16_384)
            ))
            seq += 1
        }

        events.sort { lhs, rhs in
            if lhs.timelineAt != rhs.timelineAt { return lhs.timelineAt < rhs.timelineAt }
            return lhs.sequence < rhs.sequence
        }

        let fold = localOnly ? nil : WorkFold(message: message, streaming: streaming)
        let title = message.author?.isEmpty == false ? message.author! : "Cantrip"
        return LauncherTurnActivityModel(
            messageID: message.id,
            turnTitle: title,
            turnTimestamp: message.createdAt,
            completedAt: message.completedAt,
            isStreaming: streaming,
            timeline: events,
            notesText: fold?.notes,
            noteCount: fold?.split.notes ?? 0
        )
    }

    func summarySegments(now: Date) -> [(text: String, tone: SummaryTone)] {
        var parts: [(String, SummaryTone)] = []

        if isStreaming, let latest = timeline.last,
           [.step, .subagent, .reasoning].contains(latest.kind), !latest.title.isEmpty {
            parts.append((latest.title, latest.isFailed ? .danger : .muted))
        }

        if let latest = latestBuild {
            let dur = LauncherActivityFormat.liveDuration(startedAt: latest.startedAt, finishedAt: latest.finishedAt, now: now)
            let label = [latest.title, dur].compactMap { $0 }.joined(separator: " ")
            let tone: SummaryTone = latest.state == "failed" ? .danger : (latest.isActive ? .active : .muted)
            parts.append((label, tone))
        }

        if !consultations.isEmpty {
            let done = consultations.filter { !$0.isActive }.count
            let active = consultations.filter(\.isActive).count
            if done > 0 && active > 0 {
                parts.append(("\(done) \(done == 1 ? "consult" : "consults") done", .muted))
                parts.append(("\(active) working", .warning))
            } else if active > 0 {
                parts.append(("\(active) \(active == 1 ? "consult" : "consults") working", .warning))
            } else {
                parts.append(("\(done) \(done == 1 ? "consultation" : "consultations") complete", .muted))
            }
        }

        let stepOnlyCount = timeline.filter { $0.kind == .step || $0.kind == .subagent }.count
        let reasoningCount = timeline.filter { $0.kind == .reasoning }.count
        if stepOnlyCount > 0 {
            parts.append(("\(stepOnlyCount) \(stepOnlyCount == 1 ? "step" : "steps")", .muted))
        } else if reasoningCount > 0 && parts.isEmpty {
            if isRunning, let latestReasoning = timeline.last(where: { $0.kind == .reasoning }) {
                parts.append((latestReasoning.title, .muted))
            } else {
                parts.append(("\(reasoningCount) reasoning \(reasoningCount == 1 ? "step" : "steps")", .muted))
            }
        }

        if parts.isEmpty, noteCount > 0 {
            parts.append(("\(noteCount) \(noteCount == 1 ? "note" : "notes")", .muted))
        }

        if !isRunning {
            if let start = turnTimestamp, let end = completedAt ?? timeline.compactMap(\.finishedAt).max(),
               end.timeIntervalSince(start) >= 1,
               let dur = LauncherActivityFormat.duration(end.timeIntervalSince(start)) {
                parts.append((dur, .muted))
            }
            if let ts = LauncherActivityFormat.clock(completedAt ?? timeline.map(\.timelineAt).max() ?? turnTimestamp) {
                parts.append((ts, .muted))
            }
        } else if let start = turnTimestamp ?? timeline.compactMap(\.startedAt).min(),
                  let live = LauncherActivityFormat.liveDuration(startedAt: start, finishedAt: nil, now: now),
                  latestBuild == nil {
            parts.append((live, .muted))
        }

        return parts
    }

    enum SummaryTone: Equatable {
        case muted, active, warning, danger
    }
}

// MARK: - Unified Activity Strip (Option 1)

struct LauncherActivityStrip: View {
    let model: LauncherTurnActivityModel
    var isSelected: Bool = false
    let onOpen: () -> Void

    @State private var expanded = false
    @State private var showResolvedFailures = false
    @State private var readingEvent: TurnActivityEvent? = nil
    /// Tool steps whose raw input/output the user opened (collapsed by default).
    @State private var openStepIDs: Set<String> = []

    private var hasReasoning: Bool {
        model.timeline.contains { $0.kind == .reasoning }
    }

    private var headerTitle: String {
        if hasReasoning {
            return model.timeline.contains(where: { $0.kind != .reasoning }) ? "Reasoning & Steps" : "Reasoning"
        }
        return "Activity"
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: model.isRunning ? 1 : 60)) { context in
            let segments = model.summarySegments(now: context.date)
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            statusGlyph
                            Text(headerTitle)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                            if !segments.isEmpty {
                                Text("·")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.tertiary)
                                Text(summaryAttributedString(segments))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(minWidth: 0, alignment: .leading)
                            }
                            Spacer(minLength: 6)
                            if model.totalItemCount > 0 {
                                Text("\(model.totalItemCount) \(model.totalItemCount == 1 ? "item" : "items")")
                                    .font(.system(size: 11.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                            }
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 42)
                        .contentShape(Rectangle())

                        if model.isRunning && !expanded {
                            progressHairline
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Expand full reasoning and chronological tool details inline")
                .accessibilityLabel(accessibilityText(segments: segments))
                .accessibilityIdentifier("launcher.activity.strip.\(model.messageID.uuidString)")

                if expanded {
                    Divider()
                    inlineExpandedTimeline
                }
            }
            .background(
                Color.primary.opacity((expanded || isSelected) ? 0.065 : 0.045),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        (expanded || isSelected) ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.09),
                        lineWidth: 1
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .sheet(item: $readingEvent) { event in
            LauncherTimelineTranscriptSheet(event: event)
        }
    }

    @ViewBuilder
    private var inlineExpandedTimeline: some View {
        let hiddenResolved = Set(model.resolvedEarlierFailedBuilds.map(\.id))
        let visibleEvents = model.timeline.filter { !hiddenResolved.contains($0.id) }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let ts = LauncherActivityFormat.clock(model.completedAt ?? model.turnTimestamp) {
                    Text(ts)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    onOpen()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.accentColor)
            }

            ForEach(visibleEvents) { event in
                inlineEventView(event)
                if event.id == model.latestBuild?.id, !model.resolvedEarlierFailedBuilds.isEmpty {
                    DisclosureGroup(isExpanded: $showResolvedFailures) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.resolvedEarlierFailedBuilds) { failed in
                                inlineEventView(failed)
                            }
                        }
                        .padding(.top, 4)
                    } label: {
                        Text("\(model.resolvedEarlierFailedBuilds.count) earlier failed \(model.resolvedEarlierFailedBuilds.count == 1 ? "attempt" : "attempts") (resolved)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let notes = model.notesText, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("PROGRESS NOTES")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    MarkdownContent(text: notes, size: .small, secondary: true, loadsImages: false)
                }
            }
        }
        .padding(12)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func inlineEventView(_ event: TurnActivityEvent) -> some View {
        let collapsible = LauncherStepDetailPolicy.collapsesByDefault(event.kind)
        let hasDetails = !(event.detail ?? "").isEmpty || !(event.logText ?? "").isEmpty
        let showsDetails = !collapsible || openStepIDs.contains(event.id)
        VStack(alignment: .leading, spacing: 5) {
            if collapsible && hasDetails {
                Button {
                    if openStepIDs.contains(event.id) { openStepIDs.remove(event.id) } else { openStepIDs.insert(event.id) }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        inlineEventHeader(event)
                        Text(showsDetails ? "Hide" : (event.kind == .build ? "Log" : "Details"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: showsDetails ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showsDetails ? "Hide this step's input and output" : "Show this step's input and output")
                .accessibilityIdentifier("launcher.activity.step.\(event.id)")
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    inlineEventHeader(event)
                }
            }
            if !showsDetails, event.state == "failed",
               let summary = LauncherStepDetailPolicy.errorSummary(event.logText, event.fullOutput) {
                Text(summary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if showsDetails {
                inlineEventDetails(event)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(event.kind == .reasoning ? 0.02 : 0.038), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func inlineEventHeader(_ event: TurnActivityEvent) -> some View {
                Image(systemName: event.kind == .reasoning ? "brain" : (event.state == "failed" ? "xmark.circle.fill" : "terminal"))
                    .font(.system(size: 11))
                    .foregroundStyle(event.state == "failed" ? Color.red : (event.kind == .reasoning ? Color.secondary : Color.green))
                Text(event.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                if let ts = LauncherActivityFormat.clock(event.finishedAt ?? event.startedAt ?? event.timelineAt) {
                    Text(ts)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let dur = LauncherActivityFormat.duration(event.durationSeconds) {
                    Text("· \(dur)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if event.kind == .consultation, !(event.fullOutput ?? "").isEmpty, !event.isActive {
                    Button("Full ›") { readingEvent = event }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.borderless)
                }
    }

    @ViewBuilder
    private func inlineEventDetails(_ event: TurnActivityEvent) -> some View {
            if let detail = event.detail, !detail.isEmpty {
                if event.kind == .reasoning {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.primary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxHeight: 160)
                    .padding(7)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            if let log = event.logText, !log.isEmpty {
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    Text(log)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .padding(7)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if model.isRunning {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.72)
                .frame(width: 15, height: 15)
        } else if model.needsInput {
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(.orange)
        } else if model.hasUnresolvedFailure {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(.red)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(.green)
        }
    }

    private var progressHairline: some View {
        GeometryReader { geo in
            let fraction = max(0.18, min(1.0, model.progressFraction ?? 0.58))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.06))
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.green.opacity(0.85)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 2)
    }

    private func summaryAttributedString(_ segments: [(text: String, tone: LauncherTurnActivityModel.SummaryTone)]) -> AttributedString {
        var result = AttributedString()
        for (idx, seg) in segments.enumerated() {
            if idx > 0 {
                var sep = AttributedString(" · ")
                sep.foregroundColor = .secondary.opacity(0.65)
                result.append(sep)
            }
            var piece = AttributedString(seg.text)
            piece.foregroundColor = color(for: seg.tone)
            piece.font = .system(size: 12, weight: seg.tone == .muted ? .regular : .medium).monospacedDigit()
            result.append(piece)
        }
        return result
    }

    private func color(for tone: LauncherTurnActivityModel.SummaryTone) -> Color {
        switch tone {
        case .muted: return .secondary
        case .active: return .accentColor
        case .warning: return .orange
        case .danger: return .red
        }
    }

    private func accessibilityText(segments: [(text: String, tone: LauncherTurnActivityModel.SummaryTone)]) -> String {
        let joined = segments.map(\.text).joined(separator: ", ")
        return joined.isEmpty ? "Activity" : "Activity: \(joined)"
    }
}

// MARK: - Inspector -> Activity Drill-Down (Launcher)

enum LauncherActivityFilter: String, CaseIterable, Identifiable {
    case all
    case builds
    case agents
    case steps

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All"
        case .builds: return "Builds"
        case .agents: return "Agents"
        case .steps: return "Steps"
        }
    }
}

struct LauncherActivityInspectorView: View {
    let model: LauncherTurnActivityModel?
    let hasLaterTurns: Bool
    let onSelectLatest: () -> Void

    @State private var filter: LauncherActivityFilter = .all
    @State private var showFullDetails = true
    @State private var expandedIDs: Set<String> = []
    @State private var collapsedIDs: Set<String> = []
    @State private var showResolvedFailures = false
    @State private var readingEvent: TurnActivityEvent? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let model {
                headerRow(model)
                filterBar(model)
                // Opens on the newest step, follows new ones while the turn runs, and shows
                // "Jump to latest" once the user scrolls up.
                LauncherFollowingScrollView(resetKey: "\(model.messageID.uuidString)|\(filter.rawValue)", accessibilityPrefix: "launcher.activity.inspector") {
                    VStack(alignment: .leading, spacing: 8) {
                        switch filter {
                        case .all:
                            timelineBody(model)
                        case .builds:
                            buildsBody(model)
                        case .agents:
                            agentsGroupedBody(model)
                        case .steps:
                            stepsBody(model)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Text("Select any turn’s Activity strip to inspect its chronological timeline, build logs, and consultations.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
        }
        .sheet(item: $readingEvent) { event in
            LauncherTimelineTranscriptSheet(event: event)
        }
    }

    private func headerRow(_ model: LauncherTurnActivityModel) -> some View {
        HStack(spacing: 6) {
            Text(model.turnTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            if let ts = LauncherActivityFormat.clock(model.turnTimestamp) {
                Text(ts)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if model.isRunning {
                Text("Working")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
            Spacer()
            if hasLaterTurns {
                Button("Latest", action: onSelectLatest)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        }
    }

    private func filterBar(_ model: LauncherTurnActivityModel) -> some View {
        HStack(spacing: 4) {
            ForEach(LauncherActivityFilter.allCases) { item in
                let count = countFor(item, in: model)
                let active = filter == item
                Button {
                    filter = item
                } label: {
                    Text(count > 0 ? "\(item.title) (\(count))" : item.title)
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? .primary : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func countFor(_ filter: LauncherActivityFilter, in model: LauncherTurnActivityModel) -> Int {
        switch filter {
        case .all: return max(0, model.timeline.count - model.resolvedEarlierFailedBuilds.count)
        case .builds: return model.builds.count
        case .agents: return model.consultations.count
        case .steps: return model.steps.count
        }
    }

    @ViewBuilder
    private func timelineBody(_ model: LauncherTurnActivityModel) -> some View {
        let hiddenResolvedIDs = Set(model.resolvedEarlierFailedBuilds.map(\.id))
        let visibleEvents = model.timeline.filter { !hiddenResolvedIDs.contains($0.id) }

        if visibleEvents.isEmpty && (model.notesText ?? "").isEmpty {
            Text("No activity recorded for this turn yet.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }

        ForEach(visibleEvents) { event in
            timelineRow(event)
            if event.id == model.latestBuild?.id, !model.resolvedEarlierFailedBuilds.isEmpty {
                resolvedFailuresDisclosure(model.resolvedEarlierFailedBuilds)
            }
        }

        if let notes = model.notesText, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DisclosureGroup("Progress notes") {
                MarkdownContent(text: notes, size: .small, secondary: true, loadsImages: false)
                    .padding(.top, 4)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(9)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func buildsBody(_ model: LauncherTurnActivityModel) -> some View {
        if model.builds.isEmpty {
            Text("No builds or test runs in this turn.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            let resolvedIDs = Set(model.resolvedEarlierFailedBuilds.map(\.id))
            ForEach(model.builds.reversed().filter { !resolvedIDs.contains($0.id) }) { event in
                timelineRow(event)
            }
            if !model.resolvedEarlierFailedBuilds.isEmpty {
                resolvedFailuresDisclosure(model.resolvedEarlierFailedBuilds)
            }
        }
    }

    @ViewBuilder
    private func agentsGroupedBody(_ model: LauncherTurnActivityModel) -> some View {
        if model.consultations.isEmpty {
            Text("No agent consultations in this turn.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            let grouped = Dictionary(grouping: model.consultations) { $0.agentName ?? $0.title }
            let orderedNames = grouped.keys.sorted { a, b in
                let la = grouped[a]?.map(\.timelineAt).max() ?? .distantPast
                let lb = grouped[b]?.map(\.timelineAt).max() ?? .distantPast
                return la > lb
            }
            ForEach(orderedNames, id: \.self) { name in
                let runs = (grouped[name] ?? []).sorted { $0.timelineAt > $1.timelineAt }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        statusDot(for: runs.first?.state ?? "completed")
                        Text("@\(name)")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Text("\(runs.count) \(runs.count == 1 ? "run" : "runs")")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    ForEach(Array(runs.enumerated()), id: \.element.id) { idx, run in
                        let runNumber = runs.count - idx
                        HStack(alignment: .top, spacing: 6) {
                            Text("Run \(runNumber)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                if let detail = run.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                HStack(spacing: 5) {
                                    if let ts = LauncherActivityFormat.clock(run.finishedAt ?? run.startedAt) {
                                        Text(ts).monospacedDigit()
                                    }
                                    if let dur = LauncherActivityFormat.duration(run.durationSeconds) {
                                        Text("(\(dur))").monospacedDigit()
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 4)
                            if (run.fullOutput ?? run.detail)?.isEmpty == false, !run.isActive {
                                Button("Read ›") { readingEvent = run }
                                    .font(.caption2.weight(.semibold))
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            }
        }
    }

    @ViewBuilder
    private func stepsBody(_ model: LauncherTurnActivityModel) -> some View {
        if model.steps.isEmpty {
            Text("No reasoning or tool steps recorded yet.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        } else {
            ForEach(model.steps) { event in
                timelineRow(event)
            }
        }
    }

    private func resolvedFailuresDisclosure(_ failed: [TurnActivityEvent]) -> some View {
        DisclosureGroup(isExpanded: $showResolvedFailures) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(failed) { item in
                    timelineRow(item)
                }
            }
            .padding(.top, 6)
        } label: {
            Text("\(failed.count) earlier failed \(failed.count == 1 ? "attempt" : "attempts") (resolved)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    private func timelineRow(_ event: TurnActivityEvent) -> some View {
        // A tool step's raw input/output stays behind its own "Details" even in full mode.
        let fullMode = showFullDetails && !LauncherStepDetailPolicy.collapsesByDefault(event.kind)
        let isOpen = fullMode ? !collapsedIDs.contains(event.id) : expandedIDs.contains(event.id)
        let hasExpandableDetail = !(event.detail ?? "").isEmpty || !(event.logText ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 7) {
                statusDot(for: event.state, kind: event.kind)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(isOpen ? nil : 2)
                    HStack(spacing: 5) {
                        Text(kindLabel(event.kind))
                        if let ts = LauncherActivityFormat.clock(event.finishedAt ?? event.startedAt ?? event.timelineAt) {
                            Text("· \(ts)").monospacedDigit()
                        }
                        if let dur = LauncherActivityFormat.duration(event.durationSeconds) {
                            Text("· \(dur)").monospacedDigit()
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                if event.kind == .consultation, !(event.fullOutput ?? "").isEmpty, !event.isActive {
                    Button("Read ›") { readingEvent = event }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.borderless)
                } else if hasExpandableDetail {
                    LauncherFollowLayoutButton {
                        if fullMode {
                            if collapsedIDs.contains(event.id) { collapsedIDs.remove(event.id) } else { collapsedIDs.insert(event.id) }
                        } else {
                            if expandedIDs.contains(event.id) { expandedIDs.remove(event.id) } else { expandedIDs.insert(event.id) }
                        }
                    } label: {
                        Text(event.kind == .build && !(event.logText ?? "").isEmpty ? (isOpen ? "Hide logs" : "Logs ›") : (isOpen ? "Hide" : "Details"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !isOpen, event.state == "failed", LauncherStepDetailPolicy.collapsesByDefault(event.kind),
               let summary = LauncherStepDetailPolicy.errorSummary(event.logText, event.fullOutput) {
                Text(summary)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if isOpen {
                if let detail = event.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let log = event.logText, !log.isEmpty {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(log)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 180)
                    .padding(7)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    @ViewBuilder
    private func statusDot(for state: String, kind: TurnActivityEvent.Kind = .step) -> some View {
        switch state {
        case "running", "working", "queued", "idle":
            ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 14, height: 14)
        case "failed":
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.red)
        case "needsInput":
            Image(systemName: "questionmark.circle.fill").font(.system(size: 12)).foregroundStyle(.orange)
        case "cancelled", "stopped":
            Image(systemName: "stop.circle").font(.system(size: 12)).foregroundStyle(.secondary)
        default:
            if kind == .reasoning {
                Image(systemName: "brain").font(.system(size: 11.5)).foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.green)
            }
        }
    }

    private func kindLabel(_ kind: TurnActivityEvent.Kind) -> String {
        switch kind {
        case .reasoning: return "Reasoning"
        case .step: return "Step"
        case .build: return "Build"
        case .consultation: return "Consult"
        case .subagent: return "Subagent"
        case .note: return "Note"
        }
    }
}

private struct LauncherTimelineTranscriptSheet: View {
    let event: TurnActivityEvent
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title).font(.headline)
                    HStack(spacing: 6) {
                        if let ts = LauncherActivityFormat.clock(event.finishedAt ?? event.startedAt) {
                            Text("Finished \(ts)").monospacedDigit()
                        }
                        if let dur = LauncherActivityFormat.duration(event.durationSeconds) {
                            Text("· \(dur)").monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(event.fullOutput ?? event.detail ?? "", forType: .string)
                    copied = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let prompt = event.detail, !prompt.isEmpty {
                        Text(prompt)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Divider()
                    }
                    MarkdownContent(text: event.fullOutput ?? event.detail ?? "", size: .body, loadsImages: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 420, idealHeight: 560)
    }
}
