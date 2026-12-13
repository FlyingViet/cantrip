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

/// A Cantrip reply's reasoning as titled steps. Tool calls stay on the Mac.
struct CantripReasoningSteps: View {
    let steps: [CantripRemoteReasoningStep]
    let streaming: Bool
    /// Set when `steps` are titles only (the Mac sent `reasoningBytes`): loads their text, once the
    /// reasoning is opened.
    var load: (() async throws -> [CantripRemoteReasoningStep])? = nil
    @State private var expanded: Bool
    @State private var loaded: [CantripRemoteReasoningStep]?
    @State private var loading = false
    @State private var failure: String?
    @State private var attempt = 0

    init(steps: [CantripRemoteReasoningStep], streaming: Bool, initiallyExpanded: Bool = false,
         load: (() async throws -> [CantripRemoteReasoningStep])? = nil) {
        self.steps = steps
        self.streaming = streaming
        self.load = load
        _expanded = State(initialValue: initiallyExpanded)
    }

    private struct LoadKey: Equatable {
        let expanded: Bool
        let attempt: Int
        let hasLoader: Bool
        /// Re-fetches newly arrived summary steps while the disclosure stays open mid-stream.
        let liveStepCount: Int
    }

    /// The loaded text in place of each title it covers; titles that arrived since stay as they are.
    private var shown: [CantripRemoteReasoningStep] {
        CantripReasoningFormat.merged(titles: steps, loaded: loaded)
    }

    private var hasAnyStepDetails: Bool {
        shown.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                CantripReasoningStepList(steps: shown, streaming: streaming)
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
                        Button("Retry") { attempt += 1 }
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
                    Text(CantripReasoningFormat.markdown(latest.title))
                        .foregroundStyle(Color(.label))
                        .lineLimit(2, reservesSpace: true)
                        .accessibilityLabel("Now: \(latest.title)")
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        }
        .accessibilityHint(expanded ? "Hides the reasoning steps" : "Shows each reasoning step")
        .onChange(of: steps) { previous, updated in
            // Preserve inline step details if the reply grows past the summary threshold mid-stream.
            if previous.contains(where: { !$0.text.isEmpty }),
               updated.allSatisfy({ $0.text.isEmpty }) {
                loaded = CantripReasoningFormat.merged(titles: previous, loaded: loaded)
            }
        }
        // Opening it (or crossing into summary mode / receiving new steps while open, or Retry)
        // loads the text; a reply still being written refreshes without clearing loaded steps.
        .task(id: LoadKey(expanded: expanded, attempt: attempt, hasLoader: load != nil,
                          liveStepCount: streaming ? steps.count : 0)) {
            guard expanded, let load, loaded == nil || streaming else { return }
            loading = true
            failure = nil
            defer { loading = false }
            do {
                loaded = try await load()
            } catch is CancellationError {
                return
            } catch {
                failure = "Couldn't load the reasoning. \(error.localizedDescription)"
            }
        }
    }
}

/// Numbered reasoning steps; tapping a step shows the rest of its text.
struct CantripReasoningStepList: View {
    let steps: [CantripRemoteReasoningStep]
    var streaming = false

    /// Rows keep their identity by step number as older subagent steps scroll out.
    private var numbered: [(number: Int, step: CantripRemoteReasoningStep)] {
        steps.enumerated().map { ($1.number ?? $0 + 1, $1) }
    }

    var body: some View {
        let items = numbered
        let lastNumber = items.last?.number
        VStack(alignment: .leading, spacing: 4) {
            ForEach(items, id: \.number) { item in
                CantripReasoningStepRow(
                    step: item.step,
                    number: item.number,
                    isCurrent: streaming && item.number == lastNumber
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
    @State private var expanded = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.step == rhs.step && lhs.number == rhs.number && lhs.isCurrent == rhs.isCurrent
    }

    private var title: String {
        step.title.isEmpty ? "Step \(number)" : step.title
    }

    private var hasDetails: Bool {
        !step.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        if hasDetails {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                row
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(expanded ? "Hides this step's details" : "Shows this step's details")
        } else {
            row
                .accessibilityElement(children: .combine)
                .accessibilityLabel(accessibilityLabel)
        }
    }

    private var row: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(isCurrent ? Color(.label) : CantripReasoningFormat.secondaryText)
                .frame(minWidth: 16, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Text(CantripReasoningFormat.markdown(title))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
                if expanded {
                    Text(CantripReasoningFormat.markdown(step.text))
                        .font(.caption)
                        .foregroundStyle(CantripReasoningFormat.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if hasDetails {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(CantripReasoningFormat.secondaryText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    private var accessibilityLabel: String {
        var parts = ["Step \(number)", title]
        if isCurrent { parts.append("in progress") }
        if expanded, hasDetails { parts.append(step.text) }
        return parts.joined(separator: ", ")
    }
}
