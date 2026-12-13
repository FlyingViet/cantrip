import SwiftUI

/// Pre-parsed reasoning step ready for zero-parsing SwiftUI rendering.
struct CantripRenderedReasoningStep: Equatable, Sendable {
    let number: Int
    let rawTitle: String
    let rawBody: String
    let showHeading: Bool
    let title: AttributedString
    let body: AttributedString
}

enum CantripReasoningFormat {
    private final class CachedAttributedString {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let markdownCache: NSCache<NSString, CachedAttributedString> = {
        let cache = NSCache<NSString, CachedAttributedString>()
        cache.countLimit = 400
        return cache
    }()

    /// Secondary text that keeps 4.5:1 contrast on light backgrounds (`.secondary` is about 3.5:1).
    static let secondaryText = Color(uiColor: UIColor { traits in
        if traits.userInterfaceStyle == .dark { return .secondaryLabel }
        return traits.accessibilityContrast == .high ? .label : UIColor(white: 0.38, alpha: 1)
    })

    /// O(1) cache lookup without performing synchronous markdown parsing on the main thread.
    static func cachedMarkdown(_ text: String) -> AttributedString? {
        guard !text.isEmpty else { return AttributedString() }
        return markdownCache.object(forKey: text as NSString)?.value
    }

    /// Inline markdown (code spans, bold) from reasoning; keeps valid spans formatted even when a
    /// trailing token is incomplete mid-stream, and caches parsed results across streaming polls.
    static func markdown(_ text: String) -> AttributedString {
        guard !text.isEmpty else { return AttributedString() }
        let key = text as NSString
        if let hit = markdownCache.object(forKey: key) { return hit.value }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        markdownCache.setObject(CachedAttributedString(parsed), forKey: key)
        return parsed
    }

    /// Parses all step headings and bodies off the main thread and warms `markdownCache`, so
    /// SwiftUI `body` evaluation renders pre-parsed `AttributedString`s with zero main-thread stalls.
    static func prepareRenderedSteps(_ steps: [CantripRemoteReasoningStep]) async -> [CantripRenderedReasoningStep] {
        await Task.detached(priority: .userInitiated) {
            steps.enumerated().map { idx, step in
                let num = step.number ?? (idx + 1)
                let title = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let bodyText = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let showHeading = !title.isEmpty && !(steps.count == 1 && title.lowercased() == "reasoning" && !bodyText.isEmpty)
                return CantripRenderedReasoningStep(
                    number: num,
                    rawTitle: title,
                    rawBody: bodyText,
                    showHeading: showHeading,
                    title: showHeading ? Self.markdown(title) : AttributedString(),
                    body: bodyText.isEmpty ? AttributedString() : Self.markdown(bodyText)
                )
            }
        }.value
    }

    /// Returns the 1-based step number up to which `existing` has a contiguous prefix of complete
    /// non-empty steps strictly before the last step (leaving the last step eligible for live
    /// tail updates on `?afterStep=`).
    static func incrementalCursor(for existing: [CantripRemoteReasoningStep]) -> Int {
        guard existing.count > 1 else { return 0 }
        var finalized = 0
        for (idx, step) in existing.dropLast().enumerated() {
            let expected = idx + 1
            let number = step.number ?? expected
            guard number == expected,
                  !step.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                break
            }
            finalized = expected
        }
        return finalized
    }

    /// Merges a full or `?afterStep=` incremental reasoning response into `existing` steps.
    /// Older hosts ignore `?afterStep=` and omit `incremental: true`, returning all steps from 1,
    /// which cleanly replaces `existing` without data loss.
    static func mergeDelta(
        existing: [CantripRemoteReasoningStep],
        delta: [CantripRemoteReasoningStep],
        afterStep: Int,
        totalSteps: Int?,
        incremental: Bool
    ) -> [CantripRemoteReasoningStep] {
        guard afterStep > 0, (incremental || (delta.first?.number ?? 1) > 1) else {
            return delta
        }
        var byNumber: [Int: CantripRemoteReasoningStep] = [:]
        for (idx, step) in existing.enumerated() {
            let num = step.number ?? (idx + 1)
            if num <= afterStep {
                byNumber[num] = step
            }
        }
        for (idx, step) in delta.enumerated() {
            let num = step.number ?? (afterStep + idx + 1)
            byNumber[num] = step
        }
        var merged = byNumber.keys.sorted().compactMap { byNumber[$0] }
        if let totalSteps, totalSteps >= 0, merged.count > totalSteps {
            merged = Array(merged.prefix(totalSteps))
        }
        return merged
    }

    /// `titles` with the text of `loaded` steps, matched by step number; steps with inline text
    /// keep their newer text, while title-only steps keep loaded details and newer ones keep titles.
    static func merged(titles: [CantripRemoteReasoningStep],
                       loaded: [CantripRemoteReasoningStep]?) -> [CantripRemoteReasoningStep] {
        guard let loaded, !loaded.isEmpty else { return titles }
        let byNumber = Dictionary(loaded.enumerated().map { ($1.number ?? $0 + 1, $1) }) { first, _ in first }
        let merged = titles.enumerated().map { index, step -> CantripRemoteReasoningStep in
            if !step.text.isEmpty { return step }
            return byNumber[step.number ?? index + 1] ?? step
        }
        return merged.count >= loaded.count ? merged : loaded
    }

    /// Host steps, or the whole reasoning as one step from Mac hosts that don't split it.
    static func steps(for message: CantripRemoteMessage?, thinking: String?) -> [CantripRemoteReasoningStep] {
        let steps = (message?.reasoning ?? []).filter { !$0.title.isEmpty || !$0.text.isEmpty }
        if !steps.isEmpty { return steps }
        let text = (thinking ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : [CantripRemoteReasoningStep(title: "Reasoning", text: text)]
    }
}

/// A Cantrip reply's reasoning as titled steps, showing full untruncated step text directly
/// when expanded using the non-cancelling coalescer (`?afterStep=`) and off-main-thread Markdown cache.
struct CantripReasoningSteps: View {
    let steps: [CantripRemoteReasoningStep]
    let streaming: Bool
    /// Set when `steps` are titles only (the Mac sent `reasoningBytes`): loads their text, once the
    /// reasoning is opened.
    var load: (() async throws -> [CantripRemoteReasoningStep])? = nil
    @State private var expanded: Bool
    @State private var loaded: [CantripRemoteReasoningStep]?
    @State private var renderedSteps: [CantripRenderedReasoningStep]?
    @State private var renderedKey: String = ""
    @State private var loading = false
    @State private var failure: String?
    @State private var attempt = 0
    @State private var coalescer = CantripReasoningRefreshCoalescer()
    @State private var renderTask: Task<Void, Never>?

    init(steps: [CantripRemoteReasoningStep], streaming: Bool, initiallyExpanded: Bool = false,
         load: (() async throws -> [CantripRemoteReasoningStep])? = nil) {
        self.steps = steps
        self.streaming = streaming
        self.load = load
        _expanded = State(initialValue: initiallyExpanded)
    }

    /// The loaded text in place of each title it covers; titles that arrived since stay as they are.
    private var shown: [CantripRemoteReasoningStep] {
        CantripReasoningFormat.merged(titles: steps, loaded: loaded)
    }

    private var revisionKey: String {
        let chars = shown.reduce(0) { $0 + $1.title.count + $1.text.count }
        return "\(streaming)|\(shown.count)|\(chars)|\(attempt)"
    }

    private var hasAnyStepDetails: Bool {
        shown.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                CantripReasoningStepList(
                    steps: shown,
                    streaming: streaming,
                    expandAllDetails: true,
                    renderedSteps: renderedSteps
                )
                if loading && !hasAnyStepDetails {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini)
                        Text("Loading the reasoning…")
                    }
                    .font(.caption)
                    .foregroundStyle(CantripReasoningFormat.secondaryText)
                    .accessibilityIdentifier("cantrip.reasoning.loading")
                } else if !loading, let failure {
                    HStack(spacing: 10) {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(CantripReasoningFormat.secondaryText)
                        Button("Retry") {
                            attempt += 1
                            scheduleLoad(force: true)
                        }
                        .font(.caption)
                        .accessibilityLabel("Retry loading the reasoning")
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    if streaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "brain")
                            .foregroundStyle(CantripReasoningFormat.secondaryText)
                    }
                    Text("Reasoning")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color(.label))
                    Spacer(minLength: 8)
                    Text(CantripSubagentFormat.stepLabel(shown.count))
                        .foregroundStyle(CantripReasoningFormat.secondaryText)
                }
                if streaming, !expanded, let latest = shown.last, !latest.title.isEmpty {
                    Text(CantripReasoningFormat.cachedMarkdown(latest.title) ?? CantripReasoningFormat.markdown(latest.title))
                        .foregroundStyle(Color(.label))
                        .lineLimit(2, reservesSpace: true)
                        .accessibilityLabel("Now: \(latest.title)")
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        }
        .accessibilityHint(expanded ? "Hides the reasoning steps" : "Shows full reasoning details")
        .onChange(of: steps) { previous, updated in
            // Preserve inline step details if the reply grows past the summary threshold mid-stream.
            if previous.contains(where: { !$0.text.isEmpty }),
               updated.allSatisfy({ $0.text.isEmpty }) {
                loaded = CantripReasoningFormat.merged(titles: previous, loaded: loaded)
            }
            if expanded {
                schedulePreRender(for: shown)
                if streaming { scheduleLoad(force: false) }
            }
        }
        .onChange(of: expanded) { _, isOpen in
            if isOpen {
                schedulePreRender(for: shown)
                scheduleLoad(force: loaded == nil || streaming)
            }
        }
        .onAppear {
            if expanded {
                schedulePreRender(for: shown)
                scheduleLoad(force: loaded == nil || streaming)
            }
        }
        .onDisappear {
            coalescer.cancelAll()
            renderTask?.cancel()
            renderTask = nil
        }
    }

    @MainActor
    private func schedulePreRender(for currentSteps: [CantripRemoteReasoningStep]) {
        let key = revisionKey
        guard !currentSteps.isEmpty, renderedKey != key else { return }
        let needsParse = currentSteps.contains { step in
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
            let rendered = await CantripReasoningFormat.prepareRenderedSteps(currentSteps)
            guard !Task.isCancelled else { return }
            renderedSteps = rendered
            renderedKey = key
            renderTask = nil
        }
    }

    @MainActor
    private func scheduleLoad(force: Bool) {
        guard expanded, let load else { return }
        if !force, loaded != nil, !streaming { return }
        coalescer.schedule(messageID: "inline-steps", revision: revisionKey, force: force) {
            loading = true
            failure = nil
            defer { loading = false }
            do {
                let fetched = try await load()
                let merged = CantripReasoningFormat.merged(titles: steps, loaded: fetched)
                let preRendered = await CantripReasoningFormat.prepareRenderedSteps(merged)
                guard !Task.isCancelled else { return false }
                loaded = fetched
                renderedSteps = preRendered
                renderedKey = revisionKey
                return true
            } catch is CancellationError {
                return false
            } catch {
                failure = "Couldn't load the reasoning. \(error.localizedDescription)"
                return false
            }
        }
    }
}

/// Numbered reasoning steps. Defaults to showing full untruncated step text directly (`expandAllDetails = true`)
/// so users read the full thought sequence in one continuous view without tapping each step one by one.
struct CantripReasoningStepList: View {
    let steps: [CantripRemoteReasoningStep]
    var streaming = false
    var expandAllDetails = true
    var renderedSteps: [CantripRenderedReasoningStep]? = nil

    /// Rows keep their identity by step number as older subagent steps scroll out.
    private var numbered: [(index: Int, number: Int, step: CantripRemoteReasoningStep)] {
        steps.enumerated().map { ($0, $1.number ?? $0 + 1, $1) }
    }

    var body: some View {
        let items = numbered
        let lastNumber = items.last?.number
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items, id: \.number) { item in
                let preRendered: CantripRenderedReasoningStep? = {
                    guard let renderedSteps, item.index < renderedSteps.count else { return nil }
                    let candidate = renderedSteps[item.index]
                    let t = item.step.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let b = item.step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return candidate.number == item.number && candidate.rawTitle == t && candidate.rawBody == b ? candidate : nil
                }()
                CantripReasoningStepRow(
                    step: item.step,
                    number: item.number,
                    isCurrent: streaming && item.number == lastNumber,
                    initiallyExpanded: expandAllDetails,
                    preRendered: preRendered
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CantripReasoningStepRow: View, Equatable {
    let step: CantripRemoteReasoningStep
    let number: Int
    let isCurrent: Bool
    let preRendered: CantripRenderedReasoningStep?
    @State private var expanded: Bool

    init(
        step: CantripRemoteReasoningStep,
        number: Int,
        isCurrent: Bool,
        initiallyExpanded: Bool = true,
        preRendered: CantripRenderedReasoningStep? = nil
    ) {
        self.step = step
        self.number = number
        self.isCurrent = isCurrent
        self.preRendered = preRendered
        _expanded = State(initialValue: initiallyExpanded)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.step == rhs.step && lhs.number == rhs.number && lhs.isCurrent == rhs.isCurrent
            && lhs.preRendered == rhs.preRendered
    }

    private var title: String {
        step.title.isEmpty ? "Step \(number)" : step.title
    }

    private var hasDetails: Bool {
        !step.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var renderedTitle: AttributedString {
        if let preRendered, !preRendered.title.characters.isEmpty { return preRendered.title }
        return CantripReasoningFormat.cachedMarkdown(title) ?? CantripReasoningFormat.markdown(title)
    }

    private var renderedBody: AttributedString {
        if let preRendered, !preRendered.body.characters.isEmpty { return preRendered.body }
        return CantripReasoningFormat.cachedMarkdown(step.text) ?? CantripReasoningFormat.markdown(step.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if hasDetails {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    headerRow
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint(expanded ? "Hides this step's details" : "Shows this step's details")
            } else {
                headerRow
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(accessibilityLabel)
            }
            if expanded, hasDetails {
                Text(renderedBody)
                    .font(.caption)
                    .lineSpacing(2.5)
                    .foregroundStyle(CantripReasoningFormat.secondaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 24)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private var headerRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(isCurrent ? Color(.label) : CantripReasoningFormat.secondaryText)
                .frame(minWidth: 16, alignment: .trailing)
            Text(renderedTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if hasDetails {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(CantripReasoningFormat.secondaryText)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.minRowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private static var minRowHeight: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 28
        #endif
    }

    private var accessibilityLabel: String {
        var parts = ["Step \(number)", title]
        if isCurrent { parts.append("in progress") }
        if expanded, hasDetails { parts.append(step.text) }
        return parts.joined(separator: ", ")
    }
}

/// Monospaced block for tool commands, inputs, outputs, and unified diffs (`+`/`-`/`@@` highlighted).
/// Caps very tall logs cleanly with a one-tap `"Show full output"` expansion so long builds remain readable.
struct CantripDiffCodeBlockView: View {
    let text: String
    var label: String? = nil
    var collapsedMaxHeight: CGFloat = 240

    @Environment(\.colorScheme) private var colorScheme
    @State private var showAll = false

    private var isUnifiedDiff: Bool {
        text.contains("\n@@ ") || text.hasPrefix("diff --git") || text.hasPrefix("--- ") || text.contains("\n+++ ")
    }

    private var lineCount: Int {
        var count = 1
        for byte in text.utf8 where byte == 0x0A { count += 1 }
        return count
    }

    private var isLong: Bool {
        lineCount > 18 || text.utf8.count > 1_800
    }

    private var boxFill: Color {
        colorScheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.048)
    }

    private var boxBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.09)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label, !label.isEmpty {
                HStack(spacing: 6) {
                    Text(label.uppercased())
                        .font(.caption2.weight(.semibold))
                        .tracking(0.4)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if isLong {
                        Button(showAll ? "Collapse" : "Show all (\(lineCount) lines)") {
                            withAnimation(.easeOut(duration: 0.16)) { showAll.toggle() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                        #endif
                    }
                }
            }
            Group {
                if showAll || !isLong {
                    ScrollView(.horizontal, showsIndicators: true) {
                        codeContent
                    }
                } else {
                    ScrollView([.horizontal, .vertical], showsIndicators: true) {
                        codeContent
                    }
                    .frame(maxHeight: collapsedMaxHeight)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(boxFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(boxBorder, lineWidth: 0.75)
            )
            if label == nil, isLong {
                HStack {
                    Spacer()
                    Button(showAll ? "Collapse output" : "Show full output (\(lineCount) lines)") {
                        withAnimation(.easeOut(duration: 0.16)) { showAll.toggle() }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
                    #endif
                }
            }
        }
    }

    @ViewBuilder
    private var codeContent: some View {
        if isUnifiedDiff {
            Text(Self.attributedDiff(text, dark: colorScheme == .dark))
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(text)
                .font(.caption.monospaced())
                .foregroundStyle(.primary.opacity(colorScheme == .dark ? 0.88 : 0.86))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func attributedDiff(_ diff: String, dark: Bool) -> AttributedString {
        let addedColor: Color = dark ? Color(red: 0.36, green: 0.90, blue: 0.60) : Color(red: 0.05, green: 0.48, blue: 0.22)
        let removedColor: Color = dark ? Color(red: 1.0, green: 0.48, blue: 0.48) : Color(red: 0.76, green: 0.11, blue: 0.11)
        let hunkColor: Color = dark ? Color(red: 0.48, green: 0.76, blue: 1.0) : Color(red: 0.05, green: 0.37, blue: 0.80)
        let normalColor: Color = dark ? Color.white.opacity(0.84) : Color.black.opacity(0.82)

        var out = AttributedString()
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, line) in lines.enumerated() {
            var segment = AttributedString(idx + 1 < lines.count ? "\(line)\n" : String(line))
            if line.hasPrefix("@@") {
                segment.foregroundColor = hunkColor
            } else if line.hasPrefix("+") && !line.hasPrefix("+++") {
                segment.foregroundColor = addedColor
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                segment.foregroundColor = removedColor
            } else {
                segment.foregroundColor = normalColor
            }
            out.append(segment)
        }
        return out
    }
}
