import SwiftUI

/// Suggestions from the Mac's Proactive Scout. Nothing on a card runs until Approve; the
/// approved card then stays here with what came of it.
struct FamiliarSuggestionsSection: View {
    @ObservedObject var store: FamiliarStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.suggestions.isEmpty {
                emptyState
            } else {
                ForEach(store.suggestions) { suggestion in
                    FamiliarSuggestionCard(store: store, suggestion: suggestion)
                }
            }
            if store.snoozedCount > 0 {
                Text("\(store.snoozedCount) for later")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("familiar.suggestions.later")
            }
            if !store.approvals.isEmpty {
                Text("Approved")
                    .font(.headline)
                    .padding(.top, 8)
                    .accessibilityAddTraits(.isHeader)
                ForEach(store.approvals) { approval in
                    FamiliarApprovalCard(store: store, approval: approval)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.suggestions")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(store.scoutRunning ? "Looking for things worth doing…" : "Nothing to suggest right now")
                .font(.headline)
            Text("Familiar reads what Cantrip Home can read and suggests things here. Nothing runs until you approve it.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                Task { await store.runScoutNow() }
            } label: {
                Label("Look now", systemImage: "sparkle.magnifyingglass")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(store.scoutRunning)
            .accessibilityIdentifier("familiar.suggestions.scout")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityIdentifier("familiar.suggestions.empty")
    }
}

/// What Approve will start, in words, so approving is an informed choice.
enum FamiliarSuggestionWording {
    static func willDo(_ action: CantripSuggestionAction) -> String {
        switch action.kind {
        case "ask", "createSpace":
            let prompt = action.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return prompt.isEmpty ? "Familiar starts on this." : "Familiar will: \(prompt)"
        case "runTask": return "Runs the Home task now."
        case "openURL": return "Approve opens \(linkText(action.url)) in your browser. Nothing else happens."
        case "openSpace": return "Opens a Space in Cantrip Agent."
        default: return action.label
        }
    }

    /// Host and path, so a look-alike link can't hide behind a familiar host name.
    static func linkText(_ raw: String?) -> String {
        guard let raw, let url = URL(string: raw), let host = url.host() else { return "a link" }
        let path = url.path() == "/" ? "" : url.path()
        return host + path
    }

    static func isEditable(_ action: CantripSuggestionAction) -> Bool {
        action.kind == "ask" || action.kind == "createSpace"
    }
}

private struct FamiliarSuggestionCard: View {
    @ObservedObject var store: FamiliarStore
    let suggestion: CantripSuggestion
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsPrompt = false

    private var accent: Color {
        if suggestion.isHighUrgency { return FamiliarAtmosphereTheme.amber(colorScheme) }
        switch suggestion.category {
        case "finance": return FamiliarAtmosphereTheme.emerald(colorScheme)
        case "schedule": return FamiliarAtmosphereTheme.amber(colorScheme)
        default: return FamiliarAtmosphereTheme.sky(colorScheme)
        }
    }

    private var busy: Bool { store.busySuggestionIDs.contains(suggestion.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: suggestion.categorySymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if suggestion.isHighUrgency || suggestion.isPrivate {
                        HStack(spacing: 6) {
                            if suggestion.isHighUrgency {
                                Text("Time-sensitive")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.24), in: Capsule())
                            }
                            if suggestion.isPrivate {
                                Label("Private", systemImage: "lock.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(FamiliarRedaction.redact(suggestion.title))
                        .font(.system(size: 16, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(FamiliarLinkedText.attributed(FamiliarRedaction.redact(suggestion.summary)))
                        .font(.subheadline)
                        .foregroundStyle(.primary.opacity(0.82))
                        .tint(accent)
                        .fixedSize(horizontal: false, vertical: true)
                    if let why = suggestion.whyNow, !why.isEmpty {
                        Text(FamiliarLinkedText.attributed(FamiliarRedaction.redact(why)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .tint(accent)
                    }
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showsPrompt.toggle() }
            } label: {
                Text(FamiliarRedaction.redact(FamiliarSuggestionWording.willDo(suggestion.action)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(showsPrompt ? nil : 4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("What approving starts: \(FamiliarSuggestionWording.willDo(suggestion.action))")
            .accessibilityIdentifier("familiar.suggestion.willDo")

            HStack(spacing: 8) {
                Button {
                    Task { await store.approveSuggestion(suggestion) }
                } label: {
                    Group {
                        if busy { ProgressView() } else { Text("Approve") }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .disabled(busy)
                .accessibilityIdentifier("familiar.suggestion.approve")

                Button {
                    store.editingSuggestion = suggestion
                } label: {
                    Text("Edit").font(.subheadline.weight(.medium)).frame(minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(busy)
                .accessibilityIdentifier("familiar.suggestion.edit")

                Menu {
                    Button("In 3 hours", systemImage: "clock") { Task { await store.snoozeSuggestion(suggestion, hours: 3) } }
                    Button("Tomorrow", systemImage: "sunrise") { Task { await store.snoozeSuggestion(suggestion, hours: 18) } }
                    Button("Next week", systemImage: "calendar") { Task { await store.snoozeSuggestion(suggestion, hours: 24 * 7) } }
                } label: {
                    Text("Later").font(.subheadline.weight(.medium)).frame(minHeight: 32)
                }
                .buttonStyle(.bordered)
                .disabled(busy)
                .accessibilityIdentifier("familiar.suggestion.later")

                Menu {
                    Button("Dismiss", systemImage: "xmark") { Task { await store.dismissSuggestion(suggestion, muteTopic: false) } }
                    Button("Never suggest this", systemImage: "bell.slash", role: .destructive) {
                        Task { await store.dismissSuggestion(suggestion, muteTopic: true) }
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 30, minHeight: 32)
                } primaryAction: {
                    Task { await store.dismissSuggestion(suggestion, muteTopic: false) }
                }
                .buttonStyle(.bordered)
                .disabled(busy)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("familiar.suggestion.dismiss")
            }
            .tint(.primary)
        }
        .padding(14)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.suggestion.\(suggestion.topicKey)")
    }
}

/// An approved suggestion and its outcome: the companion's reply or the task run's result.
private struct FamiliarApprovalCard: View {
    @ObservedObject var store: FamiliarStore
    let approval: FamiliarApproval

    private var status: (text: String, symbol: String, color: Color) {
        switch approval.state {
        case .queued: return ("Approved · waiting to start", "clock", .secondary)
        case .working: return ("Approved · working", "ellipsis.circle", .blue)
        case .done: return ("Done", "checkmark.circle.fill", .green)
        case .failed: return ("Didn't finish", "exclamationmark.triangle.fill", .orange)
        case .opened: return ("Opened", "arrow.up.forward.circle", .secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: status.symbol).foregroundStyle(status.color)
                Text(status.text).font(.caption.weight(.semibold)).foregroundStyle(status.color)
                if approval.state == .queued || approval.state == .working { ProgressView().controlSize(.mini) }
                Spacer()
                Text(approval.approvedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("familiar.approval.state")
            Text(FamiliarRedaction.redact(approval.title))
                .font(.subheadline.weight(.semibold))
            if approval.edited {
                Text("You edited this before approving.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let outcome = approval.outcome, !outcome.isEmpty {
                Text(FamiliarLinkedText.attributed(outcome))
                    .font(.footnote)
                    .foregroundStyle(.primary.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("familiar.approval.outcome")
            }
            HStack(spacing: 12) {
                if approval.kind == "ask" || approval.kind == "createSpace" {
                    Button("Open in Companion") { store.openCompanion() }
                        .font(.footnote.weight(.semibold))
                        .accessibilityIdentifier("familiar.approval.open")
                }
                Spacer()
                if approval.state != .queued && approval.state != .working {
                    Button("Clear") { store.clearApproval(approval.id) }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .frame(minHeight: 32)
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.approval.\(approval.id)")
    }
}

/// Edit before approving: change what Familiar will do, then approve that.
struct FamiliarSuggestionEditSheet: View {
    @ObservedObject var store: FamiliarStore
    let suggestion: CantripSuggestion
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(store: FamiliarStore, suggestion: CantripSuggestion) {
        self.store = store
        self.suggestion = suggestion
        _text = State(initialValue: suggestion.action.prompt ?? "")
    }

    private var editable: Bool { FamiliarSuggestionWording.isEditable(suggestion.action) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(FamiliarRedaction.redact(suggestion.title)).font(.headline)
                    Text(FamiliarRedaction.redact(suggestion.summary)).font(.subheadline).foregroundStyle(.secondary)
                }
                if editable {
                    Section {
                        TextEditor(text: $text)
                            .frame(minHeight: 160)
                            .accessibilityIdentifier("familiar.edit.prompt")
                    } header: {
                        Text("What Familiar will do")
                    } footer: {
                        Text(store.supportsEditedApproval
                             ? "Approve runs your version. Sending, buying or booking still asks you first."
                             : "Update Cantrip on your Mac to approve an edited version here. Until then, send it to the companion yourself.")
                    }
                } else {
                    Section {
                        Text(FamiliarSuggestionWording.willDo(suggestion.action))
                    } footer: {
                        Text("This suggestion doesn't take a prompt. Ask the companion for something different instead.")
                    }
                }
            }
            .navigationTitle("Edit suggestion")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editable && store.supportsEditedApproval {
                        Button("Approve") {
                            let edited = text
                            dismiss()
                            Task { await store.approveSuggestion(suggestion, editedPrompt: edited) }
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("familiar.edit.approve")
                    } else {
                        Button("Ask companion") {
                            let prompt = editable ? text : "About the suggestion “\(suggestion.title)”: "
                            dismiss()
                            store.askFamiliarInChat(prompt)
                        }
                        .accessibilityIdentifier("familiar.edit.ask")
                    }
                }
            }
        }
    }
}

enum FamiliarLinkedText {
    static func attributed(_ text: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        var result = parsed

        var offset = 0
        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            let length = slice.count
            if run.link != nil {
                let start = result.characters.index(result.startIndex, offsetBy: offset)
                let end = result.characters.index(start, offsetBy: length)
                result[start..<end].underlineStyle = .single
            } else {
                for item in CantripRichText.detectedWebLinks(in: slice) {
                    guard let range = Range(item.range, in: slice) else { continue }
                    let localStart = slice.distance(from: slice.startIndex, to: range.lowerBound)
                    let localLength = slice.distance(from: range.lowerBound, to: range.upperBound)
                    let start = result.characters.index(result.startIndex, offsetBy: offset + localStart)
                    let end = result.characters.index(start, offsetBy: localLength)
                    result[start..<end].link = item.url
                    result[start..<end].underlineStyle = .single
                }
            }
            offset += length
        }
        return result
    }
}
