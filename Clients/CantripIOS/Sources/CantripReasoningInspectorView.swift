import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Open-Tab Reasoning Data Model

/// One assistant turn's reasoning metadata inside the currently open tab/session.
struct CantripReasoningTurnModel: Identifiable, Equatable {
    let messageID: String
    let sessionID: String
    let turnNumber: Int
    let author: String
    let createdAt: TimeInterval?
    let completedAt: TimeInterval?
    let isStreaming: Bool
    let inlineSteps: [CantripRemoteReasoningStep]
    let reasoningBytes: Int

    var id: String { messageID }

    var stepCount: Int {
        max(inlineSteps.count, reasoningBytes > 0 ? 1 : 0)
    }

    var latestTitle: String? {
        for step in inlineSteps.reversed() {
            let trimmed = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// True if any inline step has body text, or if full untruncated text must be fetched from the host.
    var needsFullFetch: Bool {
        guard reasoningBytes > 0 else { return false }
        return inlineSteps.isEmpty || inlineSteps.contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Fingerprint that changes whenever live streaming reasoning grows, triggering automatic refresh.
    var liveRevisionKey: String {
        let inlineChars = inlineSteps.reduce(0) { $0 + $1.title.count + $1.text.count }
        return "\(messageID)|\(isStreaming)|\(reasoningBytes)|\(inlineSteps.count)|\(inlineChars)|\(latestTitle ?? "")"
    }

    static func inlineSteps(for message: CantripRemoteMessage) -> [CantripRemoteReasoningStep] {
        let direct = CantripReasoningFormat.steps(for: message, thinking: message.thinking)
        if !direct.isEmpty { return direct }
        guard let timeline = message.activityTimeline else { return [] }
        return timeline
            .filter { $0.kind == "reasoning" && (!$0.title.isEmpty || !($0.detail ?? "").isEmpty) }
            .enumerated()
            .map { idx, ev in
                CantripRemoteReasoningStep(
                    title: ev.title,
                    text: ev.detail ?? "",
                    number: ev.stepNumber ?? (idx + 1)
                )
            }
    }

    static func hasReasoning(_ message: CantripRemoteMessage) -> Bool {
        guard message.isAssistantReply else { return false }
        if (message.reasoningBytes ?? 0) > 0 { return true }
        return !inlineSteps(for: message).isEmpty
    }

    static func turns(in session: CantripRemoteSession?) -> [CantripReasoningTurnModel] {
        guard let session else { return [] }
        let liveID = session.liveReplyID
        var result: [CantripReasoningTurnModel] = []
        var number = 0
        for message in session.transcript where hasReasoning(message) {
            number += 1
            let steps = inlineSteps(for: message)
            let fallbackAuthor = session.isCantripHome == true ? "Cantrip Home" : "Assistant"
            result.append(CantripReasoningTurnModel(
                messageID: message.id,
                sessionID: session.id,
                turnNumber: number,
                author: (message.author?.isEmpty == false ? message.author! : fallbackAuthor),
                createdAt: message.createdAt,
                completedAt: message.completedAt,
                isStreaming: message.id == liveID,
                inlineSteps: steps,
                reasoningBytes: message.reasoningBytes ?? 0
            ))
        }
        return result
    }

    static func chipSummary(for message: CantripRemoteMessage, streaming: Bool) -> String {
        if streaming, let latest = message.activityTimeline?.last, !latest.title.isEmpty,
           ["step", "subagent", "reasoning"].contains(latest.kind) {
            return latest.title
        }
        let steps = inlineSteps(for: message)
        if streaming, let latest = steps.reversed().first(where: { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.title {
            return latest
        }
        let count = max(steps.count, (message.reasoningBytes ?? 0) > 0 ? 1 : 0)
        if count == 1, let title = steps.first?.title.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title.lowercased() != "reasoning" {
            return title
        }
        return "\(count) \(count == 1 ? "step" : "steps")"
    }

    static func plainCopyText(steps: [CantripRemoteReasoningStep]) -> String {
        steps.enumerated().map { index, step in
            let num = step.number ?? (index + 1)
            let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, !body.isEmpty {
                return "\(num). \(title)\n\(body)"
            }
            if !body.isEmpty { return body }
            return "\(num). \(title)"
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }
}

// MARK: - Subtle Inline Turn Reasoning Affordance

/// Clean, low-noise inline pill shown on assistant turns that have model reasoning.
/// Tapping opens Inspector -> Activity scrolled to that turn's chronological reasoning + tool trace.
struct CantripTurnReasoningChip: View {
    let message: CantripRemoteMessage
    let streaming: Bool
    var isSelected: Bool = false
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var minChipHeight: CGFloat {
        #if os(macOS)
        return 36
        #else
        return 44
        #endif
    }

    private var summary: String {
        CantripReasoningTurnModel.chipSummary(for: message, streaming: streaming)
    }

    private var surfaceFill: Color {
        if colorScheme == .dark {
            return isSelected ? Color(red: 0.145, green: 0.165, blue: 0.215) : Color(red: 0.10, green: 0.112, blue: 0.142)
        }
        return isSelected ? Color.accentColor.opacity(0.11) : Color.black.opacity(0.036)
    }

    private var borderStroke: Color {
        if isSelected {
            return CantripHomeTheme.accentSky.opacity(0.55)
        }
        return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.10)
    }

    private var liveTint: Color {
        colorScheme == .dark ? CantripHomeTheme.workingAmber : Color(red: 0.60, green: 0.33, blue: 0.0)
    }

    var body: some View {
        Button(action: onOpen) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            chipGlyph
                            Text("Reasoning")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 4)
                            Text(streaming ? "Live" : "Read")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(streaming ? liveTint : Color.secondary)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        if !summary.isEmpty {
                            Text(summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                } else {
                    HStack(spacing: 7) {
                        chipGlyph
                        Text("Reasoning")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                        if !summary.isEmpty {
                            Text("·")
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)
                            Text(summary)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 4)
                        Text(streaming ? "Live" : "Read")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(streaming ? liveTint : Color.secondary)
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                }
            }
            .frame(minHeight: minChipHeight)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(borderStroke, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reasoning: \(summary)")
        .accessibilityHint("Opens full reasoning and activity timeline in the Inspector")
        .accessibilityIdentifier("cantrip.reasoning.chip.\(message.id)")
    }

    @ViewBuilder
    private var chipGlyph: some View {
        if streaming {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: "brain.head.profile")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isSelected ? CantripHomeTheme.accentSky : Color.secondary)
                .frame(width: 14, height: 14)
        }
    }
}

/// Serializes and coalesces live reasoning refreshes per message without cancelling in-flight HTTP
/// requests whenever `reasoningBytes` ticks on a fast streaming poll.
@MainActor
final class CantripReasoningRefreshCoalescer {
    private struct Entry {
        var desiredRevision: String
        var fetchedRevision: String?
        var forcePending: Bool = false
        var minInterval: Duration = .zero
        var lastFinishedAt: ContinuousClock.Instant? = nil
        var latestRun: @MainActor () async -> Bool
        var task: Task<Void, Never>?
    }

    private var entries: [String: Entry] = [:]

    func schedule(
        messageID: String,
        revision: String,
        force: Bool,
        minInterval: Duration = .zero,
        run: @escaping @MainActor () async -> Bool
    ) {
        var entry = entries[messageID] ?? Entry(desiredRevision: revision, minInterval: minInterval, latestRun: run)
        entry.desiredRevision = revision
        entry.minInterval = minInterval
        // Always refresh the run closure so a coalesced follow-up sees the latest SwiftUI view state.
        entry.latestRun = run
        if force { entry.forcePending = true }

        // If a fetch is already running for this message, leave it undisturbed — the loop will
        // issue a single coalesced follow-up fetch as soon as the current request finishes.
        if entry.task != nil {
            entries[messageID] = entry
            return
        }
        guard entry.forcePending || entry.fetchedRevision != revision else {
            entries[messageID] = entry
            return
        }

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, var current = self.entries[messageID] {
                    current.task = nil
                    self.entries[messageID] = current
                }
            }
            let clock = ContinuousClock()
            while !Task.isCancelled {
                guard let self, var current = self.entries[messageID] else { break }
                let targetRevision = current.desiredRevision
                let shouldRun = current.forcePending || current.fetchedRevision != targetRevision
                guard shouldRun else { break }
                let interval = current.minInterval
                if !current.forcePending, interval > .zero, let last = current.lastFinishedAt {
                    let elapsed = last.duration(to: clock.now)
                    if elapsed < interval {
                        let remaining = interval - elapsed
                        // check:allow-timer: bounded coalescing pause between live reasoning delta fetches
                        try? await Task.sleep(for: remaining)
                        guard !Task.isCancelled, let refreshed = self.entries[messageID] else { break }
                        current = refreshed
                    }
                }
                let finalTargetRevision = current.desiredRevision
                let runClosure = current.latestRun
                current.forcePending = false
                self.entries[messageID] = current

                let succeeded = await runClosure()
                guard !Task.isCancelled, var after = self.entries[messageID] else { break }
                after.lastFinishedAt = clock.now
                if succeeded {
                    after.fetchedRevision = finalTargetRevision
                    self.entries[messageID] = after
                } else {
                    self.entries[messageID] = after
                    break
                }
                if !after.forcePending && after.desiredRevision == finalTargetRevision {
                    break
                }
            }
        }
        entry.task = task
        entries[messageID] = entry
    }

    func cancelAll() {
        for entry in entries.values { entry.task?.cancel() }
        entries.removeAll()
    }
}

/// Tiny leaf view that isolates 1-second `TimelineView` ticking to an actively running elapsed-time
/// text label so enclosing reasoning/code/markdown hierarchies never re-evaluate every second.
struct CantripLiveElapsedText: View {
    let startedAt: TimeInterval
    let finishedAt: TimeInterval?
    let isActive: Bool
    var prefix: String = ""

    var body: some View {
        if isActive {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let dur = CantripActivityTimeFormat.liveDuration(
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    now: context.date
                ) {
                    Text("\(prefix)\(dur)").monospacedDigit()
                }
            }
        } else if let dur = CantripActivityTimeFormat.liveDuration(
            startedAt: startedAt,
            finishedAt: finishedAt,
            now: Date()
        ) {
            Text("\(prefix)\(dur)").monospacedDigit()
        }
    }
}

// MARK: - Inspector -> Reasoning Segment (Scoped to Currently Open Tab)

/// Dedicated Inspector -> Reasoning tab scoped to the currently open tab/conversation.
/// Displays every turn's full untruncated reasoning text comfortably with timestamps, live streaming
/// updates, copy support, and direct jump-to-turn scrolling from inline chat chips.
struct CantripReasoningInspectorSegmentView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Binding var selectedMessageID: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var loadedByMessage: [String: [CantripRemoteReasoningStep]] = [:]
    @State private var renderedByMessage: [String: [CantripRenderedReasoningStep]] = [:]
    @State private var renderedKeyByMessage: [String: String] = [:]
    @State private var latestTurnsByMessage: [String: CantripReasoningTurnModel] = [:]
    @State private var loadingIDs: Set<String> = []
    @State private var errorByMessage: [String: String] = [:]
    @State private var copiedMessageID: String? = nil
    @State private var fetchCoalescer = CantripReasoningRefreshCoalescer()
    @State private var renderTasks: [String: Task<Void, Never>] = [:]

    private var session: CantripRemoteSession? { remote.selectedSession }
    private var turns: [CantripReasoningTurnModel] { CantripReasoningTurnModel.turns(in: session) }

    private var activeTargetID: String? {
        if let selected = selectedMessageID, turns.contains(where: { $0.messageID == selected }) {
            return selected
        }
        return turns.last?.messageID
    }

    var body: some View {
        VStack(spacing: 0) {
            if let session {
                headerBar(session: session)
                Divider().overlay(CantripHomeTheme.hairline)
            }
            if turns.isEmpty {
                emptyState
            } else {
                ScrollViewReader { proxy in
                    // Opens on the newest turn's last step and follows it while streaming.
                    CantripFollowingScrollView(resetKey: session?.id ?? "", accessibilityPrefix: "inspector.reasoning") {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(turns) { turn in
                                turnCard(turn)
                                    .id(turn.messageID)
                            }
                        }
                        .padding(12)
                    }
                    .textSelection(.enabled)
                    .onAppear {
                        scrollToTarget(proxy: proxy, animated: false)
                    }
                    .onChange(of: selectedMessageID) { _, _ in
                        scrollToTarget(proxy: proxy, animated: true)
                    }
                    .onChange(of: session?.id) { _, _ in
                        fetchCoalescer.cancelAll()
                        for task in renderTasks.values { task.cancel() }
                        renderTasks.removeAll()
                        loadedByMessage.removeAll()
                        renderedByMessage.removeAll()
                        renderedKeyByMessage.removeAll()
                        latestTurnsByMessage.removeAll()
                        errorByMessage.removeAll()
                        loadingIDs.removeAll()
                        scrollToTarget(proxy: proxy, animated: false)
                    }
                    .onChange(of: turns.last?.messageID) { _, _ in
                        if let latest = turns.last, latest.isStreaming, selectedMessageID == nil || selectedMessageID == latest.messageID {
                            scrollToTarget(proxy: proxy, animated: true)
                        }
                    }
                }
            }
        }
        .onDisappear {
            fetchCoalescer.cancelAll()
            for task in renderTasks.values { task.cancel() }
            renderTasks.removeAll()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector.reasoning.root")
    }

    private func scrollToTarget(proxy: ScrollViewProxy, animated: Bool) {
        guard let target = activeTargetID else { return }
        // The newest turn opens at its newest step (bottom); an older turn picked from chat opens at its top.
        let anchor: UnitPoint = target == turns.last?.messageID ? .bottom : .top
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: anchor)
                }
            } else {
                proxy.scrollTo(target, anchor: anchor)
            }
        }
    }

    private var liveTint: Color {
        colorScheme == .dark ? CantripHomeTheme.workingAmber : Color(red: 0.60, green: 0.33, blue: 0.0)
    }

    private func headerBar(session: CantripRemoteSession) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(session.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        if session.isStreaming {
                            thinkingPill
                        }
                        if turns.count > 1, let latest = turns.last, activeTargetID != latest.messageID {
                            latestButton(targetID: latest.messageID)
                        }
                    }
                    Text(turns.isEmpty ? "Current tab" : "\(turns.count) \(turns.count == 1 ? "turn" : "turns") with reasoning")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(session.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if session.isStreaming {
                                thinkingPill
                            }
                        }
                        Text(turns.isEmpty ? "Current tab" : "\(turns.count) \(turns.count == 1 ? "turn" : "turns") with reasoning")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if turns.count > 1, let latest = turns.last, activeTargetID != latest.messageID {
                        latestButton(targetID: latest.messageID)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var thinkingPill: some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            Text("Thinking")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(liveTint)
                .fixedSize()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(liveTint.opacity(colorScheme == .dark ? 0.14 : 0.11), in: Capsule())
    }

    private func latestButton(targetID: String) -> some View {
        Button {
            selectedMessageID = targetID
        } label: {
            Text("Latest")
                .font(.caption.weight(.semibold))
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(CantripHomeTheme.accentSky.opacity(colorScheme == .dark ? 0.22 : 0.14), in: Capsule())
                #if !os(macOS)
                .frame(minWidth: 44, minHeight: 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(colorScheme == .dark ? CantripHomeTheme.accentSky : Color.accentColor)
        .accessibilityIdentifier("inspector.reasoning.latest")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("No reasoning in this tab yet", systemImage: "brain.head.profile")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text("When a model shares its thinking for a reply in the open tab, the full untruncated reasoning appears here turn by turn — including live updates while it works.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(16)
        .accessibilityIdentifier("inspector.reasoning.empty")
    }

    @ViewBuilder
    private func turnCard(_ turn: CantripReasoningTurnModel) -> some View {
        let isFocused = activeTargetID == turn.messageID
        let steps = CantripReasoningFormat.merged(titles: turn.inlineSteps, loaded: loadedByMessage[turn.messageID])
        let isLoading = loadingIDs.contains(turn.messageID)
        let loadError = errorByMessage[turn.messageID]
        let clock = CantripActivityTimeFormat.clock(turn.completedAt ?? turn.createdAt)
        let cardFill = colorScheme == .dark
            ? (isFocused ? Color(red: 0.135, green: 0.155, blue: 0.205) : Color(red: 0.10, green: 0.112, blue: 0.140))
            : (isFocused ? Color.accentColor.opacity(0.08) : Color.black.opacity(0.03))
        let border = isFocused
            ? CantripHomeTheme.accentSky.opacity(0.50)
            : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.09))

        VStack(alignment: .leading, spacing: 10) {
            // Turn header bar: Turn N · Author · Clock · Live pill + Copy button (stacks cleanly at AX3)
            let hasCopyText = steps.contains {
                !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(["Turn \(turn.turnNumber)", turn.author, clock].compactMap { ($0?.isEmpty == false) ? $0 : nil }.joined(separator: " · "))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        if turn.isStreaming {
                            turnLiveBadge
                        }
                        if hasCopyText {
                            turnCopyButton(turn: turn, steps: steps)
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Text("Turn \(turn.turnNumber)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(turn.author)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let clock, !clock.isEmpty {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(clock)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if turn.isStreaming {
                        turnLiveBadge
                    }
                    if hasCopyText {
                        turnCopyButton(turn: turn, steps: steps)
                    }
                }
            }

            Divider().overlay(CantripHomeTheme.hairline)

            if isLoading && steps.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading full reasoning…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            if let loadError {
                HStack(spacing: 8) {
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") {
                        scheduleReasoningRefresh(for: turn, force: true)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            // Full, untruncated per-step reasoning text rendered from off-main-thread pre-parsed
            // markdown (or O(1) cache hits) so SwiftUI body evaluation never stalls on markdown parsing.
            let renderedSteps = renderedByMessage[turn.messageID]
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                    let num = step.number ?? (idx + 1)
                    let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let bodyText = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let showHeading = !title.isEmpty && !(steps.count == 1 && title.lowercased() == "reasoning" && !bodyText.isEmpty)
                    let preRendered = (renderedSteps != nil && idx < renderedSteps!.count && renderedSteps![idx].number == num
                                       && renderedSteps![idx].rawTitle == title && renderedSteps![idx].rawBody == bodyText)
                        ? renderedSteps![idx] : nil
                    let renderedTitle = preRendered?.title
                        ?? CantripReasoningFormat.cachedMarkdown(title)
                        ?? AttributedString(title)

                    VStack(alignment: .leading, spacing: 5) {
                        if showHeading {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(num).")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(renderedTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if !bodyText.isEmpty {
                            CantripReasoningBodyText(
                                rawText: bodyText,
                                preRendered: preRendered?.body,
                                font: .callout,
                                lineSpacing: 3.5,
                                color: .primary.opacity(colorScheme == .dark ? 0.92 : 0.90)
                            )
                        }
                    }
                    .padding(.bottom, idx < steps.count - 1 ? 4 : 0)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(border, lineWidth: 1)
        )
        .onAppear {
            scheduleMarkdownPreRender(messageID: turn.messageID, key: turn.liveRevisionKey, steps: steps)
            scheduleReasoningRefresh(for: turn, force: turn.isStreaming)
        }
        .onChange(of: turn.liveRevisionKey) { _, _ in
            let currentSteps = CantripReasoningFormat.merged(titles: turn.inlineSteps, loaded: loadedByMessage[turn.messageID])
            scheduleMarkdownPreRender(messageID: turn.messageID, key: turn.liveRevisionKey, steps: currentSteps)
            scheduleReasoningRefresh(for: turn, force: turn.isStreaming)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector.reasoning.turn.\(turn.messageID)")
    }

    private var turnLiveBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(liveTint)
                .frame(width: 6, height: 6)
            Text("Live")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(liveTint)
                .fixedSize()
        }
    }

    private func turnCopyButton(turn: CantripReasoningTurnModel, steps: [CantripRemoteReasoningStep]) -> some View {
        Button {
            let copyText = CantripReasoningTurnModel.plainCopyText(steps: steps)
            guard !copyText.isEmpty else { return }
            copyToPasteboard(copyText)
            copiedMessageID = turn.messageID
        } label: {
            Label(copiedMessageID == turn.messageID ? "Copied" : "Copy",
                  systemImage: copiedMessageID == turn.messageID ? "checkmark" : "doc.on.doc")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
                #if !os(macOS)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy Turn \(turn.turnNumber) reasoning")
    }

    @MainActor
    private func scheduleMarkdownPreRender(messageID: String, key: String, steps: [CantripRemoteReasoningStep]) {
        guard !steps.isEmpty, renderedKeyByMessage[messageID] != key else { return }
        let needsParse = steps.contains { step in
            let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!title.isEmpty && CantripReasoningFormat.cachedMarkdown(title) == nil)
                || (!body.isEmpty && CantripReasoningFormat.cachedMarkdown(body) == nil)
        }
        guard needsParse else {
            renderedKeyByMessage[messageID] = key
            return
        }
        renderTasks[messageID]?.cancel()
        renderTasks[messageID] = Task {
            let rendered = await CantripReasoningFormat.prepareRenderedSteps(steps)
            guard !Task.isCancelled else { return }
            renderedByMessage[messageID] = rendered
            renderedKeyByMessage[messageID] = key
            renderTasks.removeValue(forKey: messageID)
        }
    }

    @MainActor
    private func scheduleReasoningRefresh(for turn: CantripReasoningTurnModel, force: Bool) {
        latestTurnsByMessage[turn.messageID] = turn
        guard turn.reasoningBytes > 0 else { return }
        if !force, let existing = loadedByMessage[turn.messageID],
           existing.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return
        }
        let messageID = turn.messageID
        fetchCoalescer.schedule(
            messageID: messageID,
            revision: turn.liveRevisionKey,
            force: force,
            minInterval: turn.isStreaming ? .milliseconds(300) : .zero
        ) {
            await loadFullReasoning(messageID: messageID)
        }
    }

    @MainActor
    private func loadFullReasoning(messageID: String) async -> Bool {
        guard let turn = latestTurnsByMessage[messageID], turn.reasoningBytes > 0 else { return true }
        loadingIDs.insert(messageID)
        defer { loadingIDs.remove(messageID) }
        do {
            let full = try await remote.reasoningSteps(
                sessionID: turn.sessionID,
                messageID: messageID,
                live: turn.isStreaming
            )
            let merged = CantripReasoningFormat.merged(titles: turn.inlineSteps, loaded: full)
            let rendered = await CantripReasoningFormat.prepareRenderedSteps(merged)
            guard !Task.isCancelled else { return false }
            loadedByMessage[messageID] = full
            renderedByMessage[messageID] = rendered
            renderedKeyByMessage[messageID] = turn.liveRevisionKey
            errorByMessage[messageID] = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorByMessage[messageID] = "Couldn't load full reasoning: \(error.localizedDescription)"
            return false
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

// MARK: - Direct Inline Full-Detail Reasoning & Chronological Timeline Disclosure (Chat)

/// Restores direct 1-tap inline reading of a turn's full untruncated reasoning text AND full
/// interleaved tool-call details (inputs, commands, outputs, unified diffs, builds, subagents,
/// consultations, and progress notes) in strict chronological order with timestamps — right inside
/// the chat conversation without forcing an Inspector modal or clicking open rows one by one.
///
/// Preserves every `f06d08f3` performance optimization:
/// - `?afterStep=` incremental reasoning deltas via `remote.reasoningSteps`
/// - Non-cancelling live refresh coalescing (`CantripReasoningRefreshCoalescer`)
/// - Bounded parallel remote step-detail loading hitting host `detailWorkPool`
/// - Off-main-thread cached Markdown rendering (`CantripReasoningFormat.prepareRenderedSteps`)
struct CantripInlineTurnReasoningDisclosure: View {
    let message: CantripRemoteMessage
    let sessionID: String?
    let remote: CantripRemoteModel
    let streaming: Bool
    let activityModel: CantripTurnActivityModel?
    var isSelectedInInspector: Bool = false
    var initiallyExpanded: Bool = false
    var onOpenInspector: (() -> Void)? = nil
    var onOpenTab: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var expanded: Bool
    @State private var loadedReasoning: [CantripRemoteReasoningStep]? = nil
    @State private var renderedSteps: [CantripRenderedReasoningStep]? = nil
    @State private var renderedKey: String = ""
    @State private var loadingReasoning = false
    @State private var reasoningError: String? = nil
    @State private var loadedStepsByID: [String: (input: String?, output: String?)] = [:]
    @State private var loadingStepIDs: Set<String> = []
    @State private var queuedStepRefs: [(id: String, bytes: Int)] = []
    @State private var showResolvedFailures = false
    /// Tool steps whose raw input/output the user opened; kept while the view is alive.
    @State private var expandedStepIDs: Set<String> = []
    @State private var copied = false
    @State private var readingEvent: CantripTurnActivityEvent? = nil
    @State private var fetchCoalescer = CantripReasoningRefreshCoalescer()
    @State private var renderTask: Task<Void, Never>? = nil
    @State private var stepBatchTask: Task<Void, Never>? = nil

    init(
        message: CantripRemoteMessage,
        sessionID: String?,
        remote: CantripRemoteModel,
        streaming: Bool,
        activityModel: CantripTurnActivityModel?,
        isSelectedInInspector: Bool = false,
        initiallyExpanded: Bool = false,
        initiallyOpenStepIDs: Set<String> = [],
        onOpenInspector: (() -> Void)? = nil,
        onOpenTab: ((String) -> Void)? = nil
    ) {
        self.message = message
        self.sessionID = sessionID
        self.remote = remote
        self.streaming = streaming
        self.activityModel = activityModel
        self.isSelectedInInspector = isSelectedInInspector
        self.onOpenInspector = onOpenInspector
        self.onOpenTab = onOpenTab
        _expanded = State(initialValue: initiallyExpanded)
        _expandedStepIDs = State(initialValue: initiallyOpenStepIDs)
    }

    private var hasReasoning: Bool {
        CantripReasoningTurnModel.hasReasoning(message)
    }

    private var inlineReasoningSteps: [CantripRemoteReasoningStep] {
        CantripReasoningTurnModel.inlineSteps(for: message)
    }

    private var mergedReasoningSteps: [CantripRemoteReasoningStep] {
        CantripReasoningFormat.merged(titles: inlineReasoningSteps, loaded: loadedReasoning)
    }

    private var reasoningByNumber: [Int: CantripRemoteReasoningStep] {
        Dictionary(
            mergedReasoningSteps.enumerated().map { ($1.number ?? ($0 + 1), $1) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    private var reasoningRevisionKey: String {
        let chars = inlineReasoningSteps.reduce(0) { $0 + $1.title.count + $1.text.count }
        return "\(message.id)|\(streaming)|\(message.reasoningBytes ?? 0)|\(inlineReasoningSteps.count)|\(chars)|\(inlineReasoningSteps.last?.title ?? "")"
    }

    private var stepDetailsRevisionKey: String {
        guard let timeline = activityModel?.timeline else { return "" }
        return timeline
            .filter { ($0.kind == "step" || $0.kind == "build") && !$0.isActive }
            .compactMap { ev -> String? in
                guard let actID = ev.activityID else { return nil }
                let bytes = ev.detailBytes ?? activityModel?.activitiesByID[actID]?.detailBytes ?? 0
                return bytes > 0 ? "\(actID):\(bytes)" : nil
            }
            .joined(separator: ",")
    }

    private var headerTitle: String {
        if hasReasoning {
            let toolCount = (activityModel?.timeline.filter { $0.kind != "reasoning" }.count ?? 0)
            return toolCount > 0 ? "Reasoning & Steps" : "Reasoning"
        }
        return "Activity"
    }

    private var isRunning: Bool {
        streaming || (activityModel?.isRunning == true)
    }

    private var minHeaderHeight: CGFloat {
        #if os(macOS)
        return 38
        #else
        return 44
        #endif
    }

    private var surfaceFill: Color {
        if colorScheme == .dark {
            return (expanded || isSelectedInInspector)
                ? Color(red: 0.125, green: 0.142, blue: 0.185)
                : Color(red: 0.10, green: 0.112, blue: 0.142)
        }
        return (expanded || isSelectedInInspector)
            ? Color.black.opacity(0.05)
            : Color.black.opacity(0.034)
    }

    private var borderStroke: Color {
        if isSelectedInInspector || expanded {
            return CantripHomeTheme.accentSky.opacity(colorScheme == .dark ? 0.45 : 0.38)
        }
        return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.10)
    }

    private var liveTint: Color {
        colorScheme == .dark ? CantripHomeTheme.workingAmber : Color(red: 0.60, green: 0.33, blue: 0.0)
    }

    private var semanticGreen: Color {
        colorScheme == .dark ? Color(red: 0.24, green: 0.86, blue: 0.56) : Color(red: 0.05, green: 0.48, blue: 0.24)
    }

    private var semanticRed: Color {
        colorScheme == .dark ? Color(red: 1.0, green: 0.42, blue: 0.42) : Color(red: 0.76, green: 0.11, blue: 0.11)
    }

    private func collapsedSummary(now: Date) -> String {
        if let activityModel, !activityModel.timeline.isEmpty {
            let segs = activityModel.summarySegments(now: now).map(\.text)
            if !segs.isEmpty { return segs.joined(separator: " · ") }
        }
        return CantripReasoningTurnModel.chipSummary(for: message, streaming: streaming)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if isRunning {
                    expanded.toggle()
                } else {
                    withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
                }
            } label: {
                VStack(spacing: 0) {
                    if isRunning {
                        // Isolate 1-second TimelineView ticking strictly to the collapsed header summary
                        // so live clock updates never re-evaluate expanded reasoning/code hierarchies.
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            headerLabel(summary: collapsedSummary(now: context.date))
                        }
                    } else {
                        headerLabel(summary: collapsedSummary(now: Date()))
                    }
                    if isRunning && !expanded {
                        progressHairline
                    }
                }
                .frame(minHeight: minHeaderHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(headerTitle): \(collapsedSummary(now: Date()))")
            .accessibilityHint(expanded ? "Collapses full reasoning and step details" : "Expands full reasoning and tool details inline")
            .accessibilityIdentifier("cantrip.reasoning.chip.\(message.id)")

            if expanded {
                Divider().overlay(CantripHomeTheme.hairline)
                expandedContent
            }
        }
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onChange(of: expanded) { _, isOpen in
            if isOpen {
                loadExpandedReasoning(forceReasoning: loadedReasoning == nil || streaming)
                enqueuePendingStepDetails()
            }
        }
        .onChange(of: reasoningRevisionKey) { _, _ in
            if expanded {
                loadExpandedReasoning(forceReasoning: false)
            }
        }
        .onChange(of: stepDetailsRevisionKey) { _, _ in
            if expanded {
                enqueuePendingStepDetails()
            }
        }
        .onAppear {
            if expanded {
                loadExpandedReasoning(forceReasoning: loadedReasoning == nil || streaming)
                enqueuePendingStepDetails()
            }
        }
        .onDisappear {
            fetchCoalescer.cancelAll()
            renderTask?.cancel()
            renderTask = nil
            stepBatchTask?.cancel()
            stepBatchTask = nil
            queuedStepRefs.removeAll()
            loadingStepIDs.removeAll()
        }
        .sheet(item: $readingEvent) { event in
            CantripActivityTranscriptSheet(
                event: event,
                onOpenTab: event.isAsk == true ? nil : event.tabID.map { id in { onOpenTab?(id) } }
            )
        }
    }

    @ViewBuilder
    private func headerLabel(summary: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    headerGlyph
                    Text(headerTitle)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Text(expanded ? "Hide" : (isRunning ? "Live" : "Details"))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(isRunning ? liveTint : Color.secondary)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                if !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 7) {
                headerGlyph
                Text(headerTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize()
                if !summary.isEmpty {
                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                Text(expanded ? "Hide" : (isRunning ? "Live" : "Full details"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isRunning ? liveTint : Color.secondary)
                    .fixedSize()
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    @ViewBuilder
    private var headerGlyph: some View {
        if isRunning {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        } else if activityModel?.hasUnresolvedFailure == true {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(semanticRed)
                .frame(width: 14, height: 14)
        } else if activityModel?.needsInput == true {
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(liveTint)
                .frame(width: 14, height: 14)
        } else if hasReasoning {
            Image(systemName: "brain.head.profile")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle((expanded || isSelectedInInspector) ? CantripHomeTheme.accentSky : Color.secondary)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(semanticGreen)
                .frame(width: 14, height: 14)
        }
    }

    private var progressHairline: some View {
        GeometryReader { geo in
            let safeWidth = (geo.size.width.isFinite && geo.size.width > 0) ? geo.size.width : 0
            let rawFrac = activityModel?.progressFraction ?? 0.55
            let clampedFrac = rawFrac.isFinite ? min(1.0, max(0.08, rawFrac)) : 0.55
            let barWidth = safeWidth > 0 ? min(safeWidth, max(min(28, safeWidth), safeWidth * clampedFrac)) : 0
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.06))
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [CantripHomeTheme.accentSky, semanticGreen],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: barWidth)
            }
        }
        .frame(height: 2)
    }

    private static var virtualizedExpandedMaxHeight: CGFloat {
        #if os(macOS)
        return 600
        #else
        return 520
        #endif
    }

    private func shouldVirtualizeExpanded(timeline: [CantripTurnActivityEvent]) -> Bool {
        if timeline.count > 4 || mergedReasoningSteps.count > 4 { return true }
        var totalChars = 0
        for step in mergedReasoningSteps {
            totalChars += step.text.count
            if totalChars > 3_500 { return true }
        }
        return false
    }

    /// Above this much reasoning text a turn's timeline no longer follows its newest step.
    static let followNewestStepMaxReasoningCharacters = 20_000

    static func followsNewestStep(reasoningCharacterCounts: some Sequence<Int>) -> Bool {
        var total = 0
        for count in reasoningCharacterCounts {
            total += count
            if total > followNewestStepMaxReasoningCharacters { return false }
        }
        return true
    }

    private var followsNewestStep: Bool {
        Self.followsNewestStep(reasoningCharacterCounts: mergedReasoningSteps.lazy.map { $0.text.count })
    }

    private func virtualizedTimeline(_ timeline: [CantripTurnActivityEvent]) -> some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            expandedTimelineContent(timeline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func expandedTimelineContent(_ timeline: [CantripTurnActivityEvent]) -> some View {
        if !timeline.isEmpty {
            ForEach(timeline) { event in
                inlineTimelineItem(event)
                if event.id == activityModel?.latestBuildEvent?.id,
                   let resolvedFailed = activityModel?.resolvedEarlierFailedBuilds,
                   !resolvedFailed.isEmpty {
                    resolvedFailedBuildsDisclosure(resolvedFailed)
                }
            }
        } else {
            // Reasoning-only turn (no activityTimeline entries)
            ForEach(Array(mergedReasoningSteps.enumerated()), id: \.offset) { idx, step in
                inlineReasoningStepView(step: step, index: idx, totalCount: mergedReasoningSteps.count, timestamp: step.timestamp)
            }
        }
    }

    @ViewBuilder
    private var expandedContent: some View {
        let timeline = visibleTimelineEvents
        let virtualized = shouldVirtualizeExpanded(timeline: timeline)
        VStack(alignment: .leading, spacing: 12) {
            // Action bar: Copy all + optional Inspector pin
            HStack(spacing: 10) {
                if let clock = CantripActivityTimeFormat.clock(message.completedAt ?? message.createdAt) {
                    Text(clock)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if isRunning {
                    HStack(spacing: 4) {
                        Circle().fill(liveTint).frame(width: 6, height: 6)
                        Text("Live")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(liveTint)
                    }
                }
                Spacer(minLength: 4)
                if hasCopyableContent(events: timeline) {
                    Button {
                        let payload = fullCopyText(events: timeline)
                        guard !payload.isEmpty else { return }
                        copyToPasteboard(payload)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy full reasoning and step details")
                }
                if let onOpenInspector {
                    Button {
                        onOpenInspector()
                    } label: {
                        Label("Inspector", systemImage: "sidebar.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(colorScheme == .dark ? CantripHomeTheme.accentSky : Color.accentColor)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open in Inspector")
                }
            }

            if loadingReasoning && mergedReasoningSteps.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading full reasoning…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let reasoningError {
                HStack(spacing: 8) {
                    Text(reasoningError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") {
                        loadExpandedReasoning(forceReasoning: true)
                        enqueuePendingStepDetails()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #else
                    .controlSize(.mini)
                    #endif
                }
            }

            if virtualized {
                // Virtualize oversized streaming/multi-step timelines inside a bounded viewport so
                // expanding inside non-lazy ChatTranscriptScrollView never rasterizes tens of
                // thousands of vertical points into CoreAnimation backing memory on iOS.
                if followsNewestStep {
                    // Opens on the newest step and follows new ones while streaming; scrolling up
                    // stops following and shows "Jump to latest".
                    CantripFollowingScrollView(
                        maxHeight: Self.virtualizedExpandedMaxHeight,
                        resetKey: message.id,
                        accessibilityPrefix: "cantrip.reasoning.inline.\(message.id)"
                    ) {
                        virtualizedTimeline(timeline)
                    }
                } else {
                    // Very long reasoning: rows tens of thousands of points tall make a lazy list
                    // re-estimate its height on every streamed update when it is held at its end
                    // (4,800 pt -> 130,000 pt -> back), which freezes the main thread. Such a turn
                    // opens at its first step and stays where the reader put it.
                    ScrollView(.vertical, showsIndicators: true) {
                        virtualizedTimeline(timeline)
                    }
                    .frame(maxHeight: Self.virtualizedExpandedMaxHeight)
                }
            } else {
                VStack(alignment: .leading, spacing: timeline.isEmpty ? 10 : 12) {
                    expandedTimelineContent(timeline)
                }
            }

            if let notes = activityModel?.notesText, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("PROGRESS NOTES")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.4)
                        .foregroundStyle(.secondary)
                    ReplyCheckpointStack(text: notes) { part, _ in
                        CantripMarkdownText(markdown: part, size: .small, secondary: true)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cantrip.reasoning.inline.expanded.\(message.id)")
    }

    private var visibleTimelineEvents: [CantripTurnActivityEvent] {
        guard let activityModel, !activityModel.timeline.isEmpty else { return [] }
        let hiddenResolved = Set(activityModel.resolvedEarlierFailedBuilds.map(\.id))
        return activityModel.timeline.filter { !hiddenResolved.contains($0.id) }
    }

    @ViewBuilder
    private func inlineTimelineItem(_ event: CantripTurnActivityEvent) -> some View {
        switch event.kind {
        case "reasoning":
            let num = event.stepNumber ?? 1
            let step = reasoningByNumber[num] ?? CantripRemoteReasoningStep(
                title: event.title,
                text: event.detail ?? "",
                number: num,
                timestamp: event.finishedAt ?? event.startedAt
            )
            let idx = mergedReasoningSteps.firstIndex(where: { ($0.number ?? 0) == num }) ?? max(0, num - 1)
            inlineReasoningStepView(
                step: step,
                index: idx,
                totalCount: max(mergedReasoningSteps.count, 1),
                timestamp: event.finishedAt ?? event.startedAt ?? (event.timelineAt > 0 ? event.timelineAt : nil)
            )
        default:
            inlineToolOrActivityItem(event)
        }
    }

    @ViewBuilder
    private func inlineReasoningStepView(
        step: CantripRemoteReasoningStep,
        index: Int,
        totalCount: Int,
        timestamp: TimeInterval?
    ) -> some View {
        let num = step.number ?? (index + 1)
        let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyText = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let showHeading = !title.isEmpty && !(totalCount == 1 && title.lowercased() == "reasoning" && !bodyText.isEmpty)
        let preRendered: CantripRenderedReasoningStep? = {
            guard let renderedSteps else { return nil }
            return renderedSteps.first { $0.number == num && $0.rawTitle == title && $0.rawBody == bodyText }
        }()
        let renderedTitle = preRendered?.title
            ?? CantripReasoningFormat.cachedMarkdown(title)
            ?? AttributedString(title)

        VStack(alignment: .leading, spacing: 5) {
            if showHeading {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(num).")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(renderedTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let clk = CantripActivityTimeFormat.clock(timestamp) {
                        Text(clk)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
            }
            if !bodyText.isEmpty {
                CantripReasoningBodyText(
                    rawText: bodyText,
                    preRendered: preRendered?.body,
                    font: .callout,
                    lineSpacing: 3.2,
                    color: .primary.opacity(colorScheme == .dark ? 0.92 : 0.90)
                )
            }
        }
    }

    @ViewBuilder
    private func inlineToolOrActivityItem(_ event: CantripTurnActivityEvent) -> some View {
        let loaded = event.activityID.flatMap { loadedStepsByID[$0] }
        let inputText = (loaded?.input?.isEmpty == false ? loaded?.input : event.detail)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let outputText = (loaded?.output?.isEmpty == false ? loaded?.output : event.logText)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isLoadingStep = event.activityID.map { loadingStepIDs.contains($0) } == true
        let rowFill = colorScheme == .dark ? Color.white.opacity(0.035) : Color.black.opacity(0.028)
        let rowBorder = colorScheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.085)
        let collapsible = CantripStepDetailPolicy.collapsesByDefault(kind: event.kind)
        let hasDetails = !(inputText ?? "").isEmpty || !(outputText ?? "").isEmpty
            || (event.detailBytes ?? event.activityID.flatMap { activityModel?.activitiesByID[$0]?.detailBytes } ?? 0) > 0
        let showsDetails = !collapsible || expandedStepIDs.contains(event.id)

        VStack(alignment: .leading, spacing: 6) {
            if collapsible && hasDetails {
                CantripStepDetailsToggle(
                    isOpen: showsDetails,
                    closedLabel: event.kind == "build" ? "Log" : "Details",
                    accessibilityID: "cantrip.reasoning.step.\(event.id)",
                    action: { toggleStepDetails(event) }
                ) {
                    inlineStepHeader(event)
                }
            } else {
                inlineStepHeader(event)
            }

            if !showsDetails, event.state == "failed",
               let summary = CantripStepDetailPolicy.errorSummary(outputText, event.fullOutput) {
                Text(summary)
                    .font(.caption.monospaced())
                    .foregroundStyle(semanticRed)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityLabel("Error: \(summary)")
            }

            if showsDetails {
                inlineStepDetails(event, inputText: inputText, outputText: outputText, isLoadingStep: isLoadingStep)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(rowBorder, lineWidth: 0.75))
    }

    @MainActor
    private func toggleStepDetails(_ event: CantripTurnActivityEvent) {
        if expandedStepIDs.contains(event.id) {
            expandedStepIDs.remove(event.id)
        } else {
            expandedStepIDs.insert(event.id)
            enqueuePendingStepDetails()
        }
    }

    @ViewBuilder
    private func inlineStepHeader(_ event: CantripTurnActivityEvent) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                stepStatusIcon(for: event)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(event.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let toolName = event.toolName, !toolName.isEmpty,
                           !event.title.localizedCaseInsensitiveContains(toolName) {
                            Text(toolName)
                                .font(.caption2.weight(.medium).monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }
                    HStack(spacing: 5) {
                        Text(kindLabel(event.kind))
                        if let clk = CantripActivityTimeFormat.clock(event.finishedAt ?? event.startedAt ?? (event.timelineAt > 0 ? event.timelineAt : nil)) {
                            Text("· \(clk)").monospacedDigit()
                        }
                        if let start = event.startedAt,
                           event.isActive || ((event.finishedAt ?? start) - start >= 0.5) {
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
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if event.kind == "consultation", !(event.fullOutput ?? event.detail ?? "").isEmpty, !event.isActive {
                    Button {
                        readingEvent = event
                    } label: {
                        Text("Full ›")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(colorScheme == .dark ? CantripHomeTheme.accentSky : Color.accentColor)
                            #if os(iOS)
                            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                            #endif
                    }
                    .buttonStyle(.plain)
                }
            }
    }

    @ViewBuilder
    private func inlineStepDetails(
        _ event: CantripTurnActivityEvent,
        inputText: String?,
        outputText: String?,
        isLoadingStep: Bool
    ) -> some View {
            if isLoadingStep {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading full step details…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let inputText, !inputText.isEmpty {
                if event.kind == "step" || event.kind == "build" {
                    CantripDiffCodeBlockView(text: inputText, label: "Input", collapsedMaxHeight: 160)
                        .equatable()
                } else {
                    Text(inputText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let outputText, !outputText.isEmpty {
                CantripDiffCodeBlockView(text: outputText, label: event.kind == "build" ? "Log" : "Output", collapsedMaxHeight: 240)
                    .equatable()
            } else if event.kind == "consultation", let fullOut = event.fullOutput, !fullOut.isEmpty, fullOut != inputText {
                Text(fullOut)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(12)
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    private func resolvedFailedBuildsDisclosure(_ failed: [CantripTurnActivityEvent]) -> some View {
        DisclosureGroup(isExpanded: $showResolvedFailures) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(failed) { item in
                    inlineToolOrActivityItem(item)
                }
            }
            .padding(.top, 6)
        } label: {
            Text("\(failed.count) earlier failed \(failed.count == 1 ? "attempt" : "attempts") (resolved)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .tint(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func stepStatusIcon(for event: CantripTurnActivityEvent) -> some View {
        if event.isActive {
            ProgressView().controlSize(.mini).frame(width: 13, height: 13)
        } else if event.state == "failed" {
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(semanticRed)
        } else if event.state == "needsInput" {
            Image(systemName: "questionmark.circle.fill").font(.system(size: 12)).foregroundStyle(liveTint)
        } else if event.kind == "build" {
            Image(systemName: "hammer.fill").font(.system(size: 11)).foregroundStyle(semanticGreen)
        } else if event.kind == "consultation" || event.kind == "subagent" {
            Image(systemName: "person.2.fill").font(.system(size: 11)).foregroundStyle(CantripHomeTheme.accentSky)
        } else {
            Image(systemName: "terminal").font(.system(size: 11)).foregroundStyle(semanticGreen)
        }
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "reasoning": return "Reasoning"
        case "build": return "Build"
        case "consultation": return "Consult"
        case "subagent": return "Subagent"
        case "note": return "Note"
        default: return "Step"
        }
    }

    private func hasCopyableContent(events: [CantripTurnActivityEvent]) -> Bool {
        if !events.isEmpty { return true }
        return mergedReasoningSteps.contains {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func fullCopyText(events: [CantripTurnActivityEvent]) -> String {
        if !events.isEmpty {
            return events.compactMap { ev -> String? in
                if ev.kind == "reasoning" {
                    let num = ev.stepNumber ?? 1
                    let step = reasoningByNumber[num]
                    let t = (step?.title ?? ev.title).trimmingCharacters(in: .whitespacesAndNewlines)
                    let b = (step?.text ?? ev.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty && !b.isEmpty { return "\(num). \(t)\n\(b)" }
                    return b.isEmpty ? t : b
                }
                let loaded = ev.activityID.flatMap { loadedStepsByID[$0] }
                let inp = loaded?.input ?? ev.detail ?? ""
                let out = loaded?.output ?? ev.logText ?? ev.fullOutput ?? ""
                var lines = ["[\(kindLabel(ev.kind))] \(ev.title)"]
                if !inp.isEmpty { lines.append("Input:\n\(inp)") }
                if !out.isEmpty { lines.append("Output:\n\(out)") }
                return lines.joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
        return CantripReasoningTurnModel.plainCopyText(steps: mergedReasoningSteps)
    }

    @MainActor
    private func loadExpandedReasoning(forceReasoning: Bool) {
        let currentSteps = mergedReasoningSteps
        schedulePreRender(steps: currentSteps)

        if let sessionID, (message.reasoningBytes ?? 0) > 0 {
            let needsFetch = forceReasoning || loadedReasoning == nil || streaming
            if needsFetch {
                fetchCoalescer.schedule(
                    messageID: message.id,
                    revision: reasoningRevisionKey,
                    force: forceReasoning,
                    minInterval: streaming ? .milliseconds(300) : .zero
                ) {
                    await fetchFullReasoning(sessionID: sessionID)
                }
            }
        }
    }

    @MainActor
    private func enqueuePendingStepDetails() {
        guard let sessionID, let activityModel else { return }
        let queuedIDs = Set(queuedStepRefs.map(\.id))
        let newRefs: [(id: String, bytes: Int)] = activityModel.timeline.compactMap { ev in
            // Input/output stays collapsed until a step is opened, so only fetch what's shown:
            // opened steps, and failed ones for their one-line error summary.
            guard (ev.kind == "step" || ev.kind == "build"),
                  !ev.isActive,
                  expandedStepIDs.contains(ev.id) || ev.state == "failed",
                  let actID = ev.activityID,
                  loadedStepsByID[actID] == nil,
                  !loadingStepIDs.contains(actID),
                  !queuedIDs.contains(actID) else { return nil }
            let bytes = ev.detailBytes ?? activityModel.activitiesByID[actID]?.detailBytes ?? 0
            guard bytes > 0 else { return nil }
            return (id: actID, bytes: bytes)
        }
        guard !newRefs.isEmpty else { return }
        queuedStepRefs.append(contentsOf: newRefs)
        if stepBatchTask == nil {
            stepBatchTask = Task {
                await drainStepDetailsQueue(sessionID: sessionID)
            }
        }
    }

    @MainActor
    private func schedulePreRender(steps: [CantripRemoteReasoningStep]) {
        let key = reasoningRevisionKey + "|\(loadedReasoning?.count ?? 0)"
        guard !steps.isEmpty, renderedKey != key else { return }
        let needsParse = steps.contains { step in
            let t = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let b = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && CantripReasoningFormat.cachedMarkdown(t) == nil)
                || (!b.isEmpty && CantripReasoningFormat.cachedMarkdown(b) == nil)
        }
        guard needsParse else {
            renderedKey = key
            return
        }
        renderTask?.cancel()
        renderTask = Task {
            let rendered = await CantripReasoningFormat.prepareRenderedSteps(steps)
            guard !Task.isCancelled else { return }
            renderedSteps = rendered
            renderedKey = key
            renderTask = nil
        }
    }

    @MainActor
    private func fetchFullReasoning(sessionID: String) async -> Bool {
        loadingReasoning = true
        defer { loadingReasoning = false }
        do {
            let fetched = try await remote.reasoningSteps(sessionID: sessionID, messageID: message.id, live: streaming)
            let merged = CantripReasoningFormat.merged(titles: inlineReasoningSteps, loaded: fetched)
            let preRendered = await CantripReasoningFormat.prepareRenderedSteps(merged)
            guard !Task.isCancelled else { return false }
            loadedReasoning = fetched
            renderedSteps = preRendered
            renderedKey = reasoningRevisionKey + "|\(fetched.count)"
            reasoningError = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            reasoningError = "Couldn't load full reasoning: \(error.localizedDescription)"
            return false
        }
    }

    /// Drains completed remote tool steps in bounded parallel batches of 4 without cancelling
    /// in-flight fetches when new steps arrive mid-stream.
    @MainActor
    private func drainStepDetailsQueue(sessionID: String) async {
        defer {
            stepBatchTask = nil
            loadingStepIDs.removeAll()
        }
        while !Task.isCancelled && !queuedStepRefs.isEmpty {
            let batchCount = min(4, queuedStepRefs.count)
            let slice = Array(queuedStepRefs.prefix(batchCount))
            queuedStepRefs.removeFirst(batchCount)
            for ref in slice { loadingStepIDs.insert(ref.id) }
            await withTaskGroup(of: (String, (input: String?, output: String?)?).self) { group in
                for item in slice {
                    let stepRef = CantripRemoteStepRef(sessionID: sessionID, messageID: message.id, stepID: item.id, bytes: item.bytes)
                    group.addTask { [remote] in
                        let loaded = try? await remote.stepDetails(stepRef)
                        return (item.id, loaded.map { ($0.input, $0.output) })
                    }
                }
                for await (actID, details) in group {
                    loadingStepIDs.remove(actID)
                    if let details {
                        loadedStepsByID[actID] = details
                    }
                }
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
